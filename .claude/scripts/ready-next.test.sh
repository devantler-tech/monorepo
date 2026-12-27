#!/usr/bin/env bash
# test-inputs: .claude/scripts/test-fixture-lib.shlib .claude/guides/work-selection.md AGENTS.md
#
# Self-test for ready-next.sh (monorepo#5725). It answers "what can I start?", so two mistakes
# matter: naming work that can't start, and printing an empty or short list for a board it didn't
# read. No network: every case uses the READY_NEXT_FIXTURE seam or a fake `gh` on PATH.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
script="$here/ready-next.sh"
tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "ready-next.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() {
  printf 'FAIL %s\n' "$*" >&2
  fail=$((fail + 1))
}

# card <repo> <number> <jq that changes it> — a startable issue, changed by the filter
card() {
  jq -n --arg r "$1" --argjson n "$2" '{isArchived: false, content: {number: $n, body: "text",
    createdAt: "2026-12-01T00:00:00Z", repository: {name: $r, isArchived: false}, issueType: {name: "Feature"},
    issueDependenciesSummary: {blockedBy: 0}, labels: {nodes: []},
    closedByPullRequestsReferences: {totalCount: 0}, issueFieldValues: {nodes: []}, parent: null}}' |
    jq "$3"
}
priority() { printf '.content.issueFieldValues.nodes = [{}, {name: "%s", field: {name: "Priority"}}]' "$1"; }
below() { printf '.content.parent = {number: 7, repository: {name: "platform"}, parent: {number: %s, repository: {name: "monorepo"}, parent: null}}' "$1"; }

# board <claims JSON> — reads cards on stdin, writes the fixture
board() {
  jq -s --argjson c "$1" '{options: ["📋 Backlog", "🫴 Ready", "🚀 Ready to Merge"], total: length, board: 500, items: ., claims: $c}' >"$tmp/board.json"
}
out=""
rc=0
run() {
  rc=0
  out=$(READY_NEXT_TODAY=2026-12-27 READY_NEXT_FIXTURE="$tmp/board.json" bash "$script" "$@" 2>&1) || rc=$?
}
expect() { # expect <name> <exit code> <exact output>
  if [ "$rc" = "$2" ] && [ "$out" = "$3" ]; then ok; else bad "$1: exit $rc, wanted $2; output:
$out"; fi
}

# 1. Order: growth and business before other work, then Priority, then age.
{
  card ksail 1 "$(priority Urgent)"
  card platform 2 "$(below 3934)"
  card platform 3 "$(below 4720) | $(priority High)"
  card business-site 4 "$(priority High) | .content.createdAt = \"2026-11-01T00:00:00Z\""
  card business-site 5 '.content.issueType.name = "Chore"'
} | board '[]'
run
expect "order" 0 "ready-next: ready=5 startable=5 growth=1 business=2 blocked=0 has-pull-request=0 claimed=0 measuring=0 unreadable=0
business High business-site#4 2026-11-01
growth High platform#3 2026-12-01
business - platform#2 2026-12-01
other Urgent ksail#1 2026-12-01
other - business-site#5 2026-12-01"

run --limit 1
if [ "$rc" = 0 ] && [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 2 ]; then ok; else bad "limit: $out"; fi

# 2. What can't be started is left out, each for its own reason, and counted.
{
  card ksail 1 '.content.issueDependenciesSummary.blockedBy = 1'
  card ksail 2 '.content.labels.nodes = [{name: "blocked"}]'
  card ksail 3 '.content.labels.nodes = [{name: "maintainer-ask"}]'
  card ksail 4 '.content.closedByPullRequestsReferences.totalCount = 1'
  card ksail 5 .
  card ksail 6 '.content.body = "**Delivered on:** 2026-12-20\n**Measure on:** 2027-01-20"'
  card ksail 7 '.isArchived = true'
  card ksail 8 '.content.repository.isArchived = true'
} | board '["ksail#5", "platform#6"]'
run
expect "left out" 0 "ready-next: ready=6 startable=0 growth=0 business=0 blocked=3 has-pull-request=1 claimed=1 measuring=1 unreadable=0"

# 3. A due measurement can start, and so can an experiment nobody has delivered yet.
{
  card ksail 1 '.content.body = "**Delivered on:** 2026-11-20\n**Measure on:** 2026-12-27"'
  card ksail 2 '.content.body = "**Measure on:** 2027-01-20"'
} | board '[]'
run
case "$rc:$out" in 0:*"startable=2 "*"measuring=0 "*) ok ;; *) bad "measurement dates: $out" ;; esac

# 4. A card that can't be read is UNKNOWN, but the others are still shown.
{
  card ksail 1 .
  card ksail 2 '.content = {}'
  card ksail 3 'del(.content.repository.isArchived)'
} | board '[]'
run
case "$rc:$out" in 2:*"unreadable=2"*"other - ksail#1 "*"UNKNOWN"*) ok ;; *) bad "unreadable card: exit $rc $out" ;; esac

# 5. An empty column is a real answer. A read of the wrong shape is not.
printf '' | board '[]'
run
expect "empty column" 0 "ready-next: ready=0 startable=0 growth=0 business=0 blocked=0 has-pull-request=0 claimed=0 measuring=0 unreadable=0"
good=$(cat "$tmp/board.json")
while IFS='|' read -r name change; do
  printf '%s' "$good" | jq "$change" >"$tmp/board.json"
  run
  case "$rc:$out" in 2:*UNKNOWN*) ok ;; *) bad "$name: exit $rc $out" ;; esac
done <<'CASES'
a page is missing|.total = 3
the unfiltered board is empty|.board = 0
the unfiltered board was not read|del(.board)
no items|del(.items)
no claims|.claims = null
no Ready status|.options = ["📋 Backlog", "🚀 Ready to Merge"]
two Ready statuses|.options += ["✅ Ready"]
CASES
if READY_NEXT_FIXTURE="$tmp/none.json" bash "$script" >/dev/null 2>&1; then bad "a missing fixture passed"; else ok; fi
for args in "--limit" "--limit x" "--limit 99999" "--all"; do
  # shellcheck disable=SC2086 # each case is a list of words
  run $args
  if [ "$rc" = 2 ]; then ok; else bad "arguments '$args' were accepted"; fi
done

# 6. The live path: a failed read at any of the three requests is UNKNOWN.
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in *'field(name:"Status")'*) step=1 ;; *'items(first:100'*) step=2 ;; *) step=3 ;; esac
[ "$step" = "${GH_FAIL_AT:-0}" ] && exit 1
case "$step" in
1) echo "{\"board\":${GH_BOARD:-500},\"options\":[\"🫴 Ready\"]}" ;;
2) cat "$GH_ITEMS" ;;
3) echo '["ksail#1"]' ;;
esac
GH
chmod +x "$tmp/bin/gh"
{ card ksail 1 .; card ksail 2 .; } | jq -s '{totalCount: 2, nodes: .}' >"$tmp/items.json"
live() { rc=0; out=$(GH_ITEMS="$tmp/items.json" GH_FAIL_AT="$1" PATH="$tmp/bin:$PATH" bash "$script" 2>&1) || rc=$?; }
live 0
case "$rc:$out" in 0:*"startable=1 "*"claimed=1 "*"ksail#2 "*) ok ;; *) bad "live read: exit $rc $out" ;; esac
for step in 1 2 3; do
  live "$step"
  case "$rc:$out" in 2:*UNKNOWN*) ok ;; *) bad "failed request $step: exit $rc $out" ;; esac
done

# An empty Ready read counts only beside a board that has items.
echo '{"totalCount": 0, "nodes": []}' >"$tmp/items.json"
live 0
case "$rc:$out" in 0:*"ready=0 "*) ok ;; *) bad "empty live column: exit $rc $out" ;; esac
GH_BOARD=0 live 0
case "$rc:$out" in 2:*UNKNOWN*) ok ;; *) bad "empty live board: exit $rc $out" ;; esac

# 7. The rules that send a run here.
# The script has no executable bit: a commit made through the API cannot set one. So every rule that
# names it must call it with bash.
for doc in AGENTS.md .claude/guides/work-selection.md; do
  text=$(cat "$root/$doc")
  case "$text" in
  *'`.claude/scripts/ready-next.sh'*) bad "$doc calls ready-next.sh by its path" ;;
  *'`bash .claude/scripts/ready-next.sh'*) ok ;;
  *) bad "$doc does not name ready-next.sh" ;;
  esac
done
section=$(awk '/^## Before a run ends$/ {on = 1; next} /^## / {on = 0} on' "$root/.claude/guides/work-selection.md")
case "$section" in
*ready-next.sh*Goal:*) ok ;;
*) bad "the guide does not send a run to ready-next.sh and the goal line before it ends" ;;
esac

completed=1
echo "ready-next.test.sh: ${pass} passed, ${fail} failed"
[ "$fail" = 0 ]
