#!/usr/bin/env bash
# plan-pace.test.sh — RED/GREEN coverage for plan-pace.sh (monorepo#5687).
#
# The cases that matter most are the ones that must not read as on pace: no reading, a store that
# cannot be read, and a week that is too young to judge. Every case uses a stand-in for
# kagent-lane-runs.sh that serves files written here, so no cluster is asked.

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/plan-pace.sh"
[ -f "$SCRIPT" ] || {
  printf 'FAIL: script not found at %s\n' "$SCRIPT" >&2
  exit 1
}

FIX=$(mktemp -d)
test_run_completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$FIX"
  if [ "${test_run_completed}" != 1 ]; then
    echo "plan-pace.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT

# The stand-in: stores/<store>/<date>/<HHMMSS>.md, one that says "missing" being a run without a report. A store with a
# file named broken fails, and one with a file named unreadable fails for its reports only.
cat >"$FIX/reader" <<'READER'
#!/usr/bin/env bash
set -euo pipefail
root=${0%/*}/stores
command=$1 run='' store=''
shift
if [ "${1:-}" != --store ]; then run=$1 && shift; fi
store=$2
[ ! -e "$root/$store/broken" ] || exit 2
case "$command" in
list)
  [ -d "$root/$store" ] || exit 0
  if [ -z "$run" ]; then (cd "$root/$store" && for d in *; do [ ! -d "$d" ] || echo "$d"; done); else
    (cd "$root/$store" && for f in "$run"/*.md; do echo "${f%.md}"; done)
  fi
  ;;
report)
  [ ! -e "$root/$store/unreadable" ] || { echo 'the report could not be read (refused)' >&2 && exit 2; }
  [ "$(cat "$root/$store/$run.md" 2>/dev/null || echo missing)" != missing ] || { echo 'the report could not be read (not-found)' >&2 && exit 2; }
  cat "$root/$store/$run.md"
  ;;
*) exit 2 ;;
esac
READER
chmod +x "$FIX/reader"

fresh() { rm -rf "$FIX/stores" && mkdir -p "$FIX/stores"; }

# run <store> <date/HHMMSS> <agent> <ended> <limit line>
run() {
  mkdir -p "$FIX/stores/$1/${2%/*}"
  printf '# kagent run\n\n- Agent: agentic-engineer/%s\n- Ended: %s\n- Outcome: completed\n%s\n\n## Final message\n\n%s\n' \
    "$3" "$4" "$5" '- Usage limit primary of 10080 minutes: 99.0% used, resets 2027-01-04T00:00:00Z' \
    >"$FIX/stores/$1/$2.md"
}
openai() { # <date/HHMMSS> <ended> <used> [<resets>] [<store>]
  run "${5:-agentic-engineer-openai}" "$1" agentic-engineer-openai-subscription "$2" \
    "- Usage limit primary of 10080 minutes: $3% used, resets ${4:-2027-01-04T00:00:00Z}"
}

failures=0
# expect <name> <exit> <text that has to be in the output> [<argument> ...]
expect() {
  local name=$1 want=$2 text=$3 got=0 out
  shift 3
  out=$(PLAN_PACE_READER="$FIX/reader" bash "$SCRIPT" "$@" 2>&1) || got=$?
  if [ "$got" = "$want" ] && [[ "$out" == *"$text"* ]]; then
    echo "PASS: $name"
  else
    printf 'FAIL: %s: exit %s, wanted %s with "%s"\n%s\n' "$name" "$got" "$want" "$text" "$out"
    failures=$((failures + 1))
  fi
}
now=2026-12-28T20:00:00Z

fresh
openai 2026-12-28/100000 2026-12-28T10:30:00Z 11.0
openai 2026-12-28/190000 2026-12-28T19:12:00Z 24.0 2027-01-04T00:00:02Z agentic-engineer-openai-2
expect 'both Engineers of a plan count, from the week'"'"'s start' 0 \
  'PACE openai ON_PACE used=24 resets=2027-01-04T00:00:02Z plan_ends=2027-01-01T00:00:02Z rate=1.25 needed=1' \
  --plan openai --now "$now"

fresh
run agentic-engineer-openai-3 2026-12-28/190000 agentic-engineer-openai-subscription-3 2026-12-28T19:12:00Z \
  '- Usage limit primary of 10080 minutes: 26.0% used, resets 2027-01-04T00:00:00Z'
expect 'a reading only in the third OpenAI store sets the pace' 0 'PACE openai ON_PACE used=26' --plan openai --now "$now"

fresh
openai 2026-12-28/100000 2026-12-28T10:30:00Z 4.0
openai 2026-12-28/190000 2026-12-28T19:12:00Z 8.0
expect 'a plan that is too slow is a finding' 1 'PACE openai TOO_SLOW used=8' --plan openai --now "$now"

fresh
openai 2026-12-28/030000 2026-12-28T04:00:00Z 9.0
expect 'six hours are needed for a rate' 2 'PACE openai TOO_EARLY' --plan openai --now 2026-12-28T05:00:00Z

fresh
openai 2026-12-28/100000 2026-12-28T10:30:00Z 100.0
expect 'a week without anything left is used up' 0 'PACE openai USED_UP' --plan openai --now "$now"

fresh
openai 2026-12-27/210000 2026-12-27T21:44:00Z 4.0 2027-01-02T22:24:59Z
openai 2026-12-28/190000 2026-12-28T19:12:00Z 24.0
expect 'an early reset ends the old week' 0 'WEEK openai ended used=4 last_reading=2026-12-27T21:44:00Z' \
  --plan openai --now "$now"
expect 'the new week is judged by itself' 0 'PACE openai ON_PACE used=24' --plan openai --now "$now"

fresh
openai 2026-12-27/210000 2026-12-27T21:44:00Z 40.0 2026-12-28T00:00:00Z
expect 'a week that is over is not the current one' 2 'PACE openai UNKNOWN' --plan openai --now "$now"

fresh
run agentic-engineer 2027-01-01/100000 agentic-engineer-claude-subscription 2027-01-01T10:00:00Z \
  '- Usage limit seven_day: 70.0% used, resets 2027-01-02T11:00:00Z'
run agent-improver 2027-01-01/180000 agent-improver-claude-subscription 2027-01-01T18:00:00Z \
  '- Usage limit seven_day: 90.0% used, resets 2027-01-02T11:00:00Z'
expect 'the Improver'"'"'s runs show the plan too, and a week that began before is judged from its first reading' 0 \
  'PACE claude ON_PACE used=90 resets=2027-01-02T11:00:00Z plan_ends=2027-01-02T05:00:00Z rate=2.5 needed=1.11' \
  --plan claude --now 2027-01-01T20:00:00Z

fresh
run agentic-engineer-openai 2026-12-28/190000 agentic-engineer-openai-api 2026-12-28T19:00:00Z \
  '- Codex error: usage_limit_exceeded'
expect 'a run paid by token, or a limit in its final message, is no reading' 2 'PACE openai UNKNOWN' \
  --plan openai --now "$now"

fresh
openai 2026-12-28/100000 2026-12-28T10:30:00Z 11.0
openai 2026-12-28/190000 2026-12-28T19:12:00Z 24.0
echo missing >"$FIX/stores/agentic-engineer-openai/2026-12-28/193000.md"
expect 'a run that left no report is skipped' 0 'PACE openai ON_PACE used=24' --plan openai --now "$now"
expect 'readings that stopped are never on pace' 2 'PACE openai UNKNOWN used=24' --plan openai --now 2026-12-29T03:13:00Z
expect 'the time since the last reading counts' 0 'rate=1.25 needed=1.07' --plan openai --now 2026-12-29T01:00:00Z
openai 2026-12-28/193000 2026-12-28T19:40:00Z 24.0 'in a while'
expect 'a limit in another form is never on pace' 2 'UNKNOWN: the' --plan openai --now "$now"
run agentic-engineer-openai 2026-12-28/193000 agentic-engineer-openai-subscription 2026-12-28T19:40:00Z ''
expect 'a run that could not read its limit is skipped' 0 'PACE openai ON_PACE used=24' --plan openai --now "$now"
: >"$FIX/stores/agentic-engineer-openai/2026-12-28/193000.md"
expect 'an empty report is never on pace' 2 'UNKNOWN: the runs of the openai plan could not be read' --plan openai --now "$now"
echo '- Agent: agentic-engineer/agentic-engineer-openai-subscription' >"$FIX/stores/agentic-engineer-openai/2026-12-28/193000.md"
expect 'a report that was cut short is never on pace' 2 'UNKNOWN: the runs of the openai plan could not be read' \
  --plan openai --now "$now"
: >"$FIX/stores/agentic-engineer-openai/unreadable"
expect 'a report that cannot be read is never on pace' 2 'UNKNOWN: the runs of the openai plan could not be read' \
  --plan openai --now "$now"

fresh
openai 2026-12-28/190000 2026-12-28T19:12:00Z 24.0
mkdir -p "$FIX/stores/agentic-engineer-openai-2" && : >"$FIX/stores/agentic-engineer-openai-2/broken"
expect 'a store that cannot be read is never on pace' 2 'UNKNOWN: the runs of the openai plan could not be read' \
  --plan openai --now "$now"

fresh
openai 2026-12-28/190000 2026-12-28T19:12:00Z 24.0
mkdir -p "$FIX/stores/agentic-engineer-openai-3"
expect 'an empty third OpenAI store still allows a pace' 0 'PACE openai ON_PACE used=24' --plan openai --now "$now"
: >"$FIX/stores/agentic-engineer-openai-3/broken"
expect 'an unavailable third OpenAI store makes the pace unknown' 2 'UNKNOWN: the runs of the openai plan could not be read' \
  --plan openai --now "$now"

fresh
openai 2026-12-28/190000 2026-12-28T19:12:00Z 8.0
expect 'a finding in one plan outweighs an unknown one' 1 'PACE claude UNKNOWN' --now "$now"

expect 'an unknown plan is refused' 2 'the plan is claude or openai' --plan other
expect 'a missing value is refused' 2 'needs a value' --plan
expect 'a time in another form is refused' 2 'the time is not' --now yesterday

test_run_completed=1
[ "$failures" = 0 ] || exit 1
echo 'plan-pace.test.sh: all cases passed'
