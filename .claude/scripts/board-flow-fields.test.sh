#!/usr/bin/env bash
# test-inputs: .claude/scripts/test-fixture-lib.shlib .claude/scripts/kata-measure-date.sh
# test-inputs: .claude/guides/issues-and-board.md .claude/plugin-consumption/agent-instances.json
# test-inputs: .claude/scripts/finops-snapshot.sh .claude/scripts/flow-scorecard.sh
# test-inputs: .claude/scripts/flow-scorecard.test.sh .claude/scripts/kagent-lane-runs.sh
# test-inputs: .claude/scripts/kagent-lane-runs.test.sh .claude/scripts/platform-live-health.sh
# test-inputs: .claude/scripts/platform-live-health.test.sh .claude/scripts/prod-kube-context.sh
# test-inputs: .claude/scripts/prod-kube-context.test.sh .claude/scripts/squash-closing-keywords.sh
# test-inputs: .claude/scripts/squash-closing-keywords.test.sh .github/workflows/ci.yaml AGENTS.md
#
# Self-test for board-flow-fields.sh (monorepo#4992). The checks that matter are the fail-closed
# ones: a board read that fails, returns the wrong shape, uses a status name the board does not
# have, or comes back empty must exit 2 (UNKNOWN), never 0. A clean pass on a read that examined
# nothing is the exact failure this check exists to prevent.
#
# Board access goes through the BOARD_FLOW_FIXTURE seam or a fake `gh` on PATH; no network.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.claude/scripts/test-fixture-lib.shlib
source "$here/test-fixture-lib.shlib" || exit 2
script="$here/board-flow-fields.sh"
tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "board-flow-fields.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT

pass=0
fail=0
# These boards hold a few cards each. Ready 1b tests the line that a short list adds.
export BOARD_READY_MIN=0
STATUS='🏃🏻‍♂️ In Progress'

check() { # check <name> <expected-exit> <actual-exit> <output> [needle] [absent-needle]
  local name="$1" want="$2" got="$3" hay="$4" needle="${5:-}" absent="${6:-}"
  if [ "$want" != "$got" ]; then
    printf 'FAIL %s: expected exit %s, got %s\n  output: %s\n' "$name" "$want" "$got" "$hay" >&2
    fail=$((fail + 1))
    return
  fi
  check_fixture_output "$name" "$hay" "$needle" "$absent"
}

# item <repo> <number> <first-started|""> <blocked-since|""> <open-blockers> [comma-separated labels]
item() {
  jq -nc --arg r "$1" --argjson n "$2" --arg fs "$3" --arg bs "$4" --argjson o "$5" --arg l "${6:-}" '
    ($l | if . == "" then [] else split(",") | map({name: .}) end) as $labels
    | {
      fs: (if $fs == "" then null else {date: $fs} end),
      bs: (if $bs == "" then null else {date: $bs} end),
      content: {
        number: $n, repository: {name: $r}, issueDependenciesSummary: {blockedBy: $o},
        labels: {totalCount: ($labels | length), nodes: $labels}
      }
    }'
}

fixture() { # fixture <file> <total> <options-json> <item>...
  local file="$1" total="$2" options="$3"
  shift 3
  printf '%s\n' "$@" | jq -s --argjson t "$total" --argjson o "$options" \
    '{total: $t, options: $o, items: map(select(. != null))}' >"$file"
}

run() { # run <fixture> [args...] → sets out, rc
  local f="$1"
  shift
  set +e
  out=$(BOARD_FLOW_FIXTURE="$f" bash "$script" "$@" 2>&1)
  rc=$?
  set -e
}

opts=$(jq -nc --arg s "$STATUS" '["📥 Backlog", $s, "✅ Done"]')

# 1. Every card complete, a blocked card with Blocked since, an unblocked card without it: clean.
fixture "$tmp/clean.json" 10 "$opts" \
  "$(item ksail 1 2026-11-01 "" 0)" "$(item platform 2 2026-11-02 2026-11-03 1)"
run "$tmp/clean.json"
check "complete cards pass" \
  0 "$rc" "$out" "in_progress=2 missing-first-started=0 missing-blocked-since=0 stale-blocked-since=0"

# 2. Each finding kind is reported against the right card, and only that card.
fixture "$tmp/findings.json" 10 "$opts" \
  "$(item ksail 1 "" "" 0)" "$(item platform 2 2026-11-02 "" 2)" \
  "$(item monorepo 3 2026-11-02 2026-11-04 0)" "$(item world-at-ruin 4 2026-11-01 2026-11-02 1)"
run "$tmp/findings.json"
check "missing First started is a finding" \
  1 "$rc" "$out" "missing-first-started ksail#1" "missing-first-started platform#2"
check "open blocker without Blocked since is a finding" \
  1 "$rc" "$out" "missing-blocked-since platform#2" "missing-blocked-since ksail#1"
check "Blocked since with every blocker closed is stale" \
  1 "$rc" "$out" "stale-blocked-since monorepo#3" "world-at-ruin#4"
check "counts match the findings" \
  1 "$rc" "$out" "in_progress=4 missing-first-started=1 missing-blocked-since=1 stale-blocked-since=1"

# 3. --summary keeps the counts and the exit code but drops the per-card lines.
run "$tmp/findings.json" --summary
check "--summary prints counts only" 1 "$rc" "$out" "missing-first-started=1" "ksail#1"

# 3b. An archived card is off the board: neither counted nor reported.
archived=$(item platform 9 "" "" 1 | jq -c '. + {isArchived: true}')
fixture "$tmp/archived.json" 10 "$opts" "$(item ksail 1 2026-11-01 "" 0)" "$archived"
run "$tmp/archived.json"
check "an archived card is ignored" 0 "$rc" "$out" "in_progress=1 missing-first-started=0" "platform#9"

# 3c. The `blocked` label marks a blocker a native dependency cannot express, so it counts as blocked.
fixture "$tmp/label-blocked.json" 10 "$opts" \
  "$(item platform 5 2026-11-01 "" 0 "area,blocked")" "$(item ksail 6 2026-11-01 2026-11-02 0 blocked)" \
  "$(item monorepo 7 2026-11-01 2026-11-02 0 area)"
run "$tmp/label-blocked.json"
check "a label-blocked card without Blocked since is a finding" 1 "$rc" "$out" "missing-blocked-since platform#5"
check "a label-blocked card with Blocked since is not stale" 1 "$rc" "$out" "stale-blocked-since monorepo#7" "ksail#6"

# 3d. A label list cut short could hide the `blocked` label, so it is UNKNOWN.
cut_labels=$(item ksail 8 2026-11-01 "" 0 area | jq -c '.content.labels.totalCount = 120')
fixture "$tmp/cut-labels.json" 10 "$opts" "$cut_labels"
run "$tmp/cut-labels.json"
check "a truncated label list is UNKNOWN" 2 "$rc" "$out" "full label list"

# 4. An empty In Progress column on a readable board is a real, clean answer.
fixture "$tmp/empty-column.json" 10 "$opts"
run "$tmp/empty-column.json"
check "an empty column on a readable board passes" 0 "$rc" "$out" "in_progress=0"

# 5. Fail-closed controls: each must be UNKNOWN for its own reason.
fixture "$tmp/empty-board.json" 0 "$opts"
run "$tmp/empty-board.json"
check "an empty unfiltered board is UNKNOWN" 2 "$rc" "$out" "unfiltered board returned no items"

fixture "$tmp/no-option.json" 10 '["📥 Backlog","In Progress"]' "$(item ksail 1 "" "" 0)"
run "$tmp/no-option.json"
check "a missing Status option is UNKNOWN, not clean" 2 "$rc" "$out" "does not exist, so the filter cannot be trusted"

jq -n --argjson o "$opts" '{total: 10, options: $o, items: [{fs: null, bs: null, content: {}}]}' >"$tmp/no-content.json"
run "$tmp/no-content.json"
check "a card that is not an issue read is UNKNOWN" 2 "$rc" "$out" "lacks its issue number"

printf '{"total": 10, "options": [], "items": "x"}' >"$tmp/shape.json"
run "$tmp/shape.json"
check "a malformed read is UNKNOWN" 2 "$rc" "$out" "not the expected shape"

run "$tmp/absent.json"
check "an unreadable fixture is UNKNOWN" 2 "$rc" "$out" "fixture unreadable"

set +e
out=$(bash "$script" --bogus 2>&1)
rc=$?
set -e
check "an unknown argument is a usage error" 2 "$rc" "$out" "unknown argument"

# 6. The live path, through a fake gh: two item pages are combined, and a failed read is UNKNOWN.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Fake gh: answers the control query and the paginated item query from env-selected files.
args="$*"
case "$args" in
  *--paginate*)
    printf '%s\n' "$args" > "$FAKE_ARGS_LOG"
    [ "${FAKE_ITEMS_FAIL:-0}" = 1 ] && exit 1
    cat "$FAKE_PAGES" ;;
  *)
    [ "${FAKE_META_FAIL:-0}" = 1 ] && exit 1
    cat "$FAKE_META" ;;
esac
STUB
chmod +x "$tmp/bin/gh"
jq -nc --argjson o "$opts" '{total: 10, options: $o}' >"$tmp/meta.json"
{
  jq -nc --argjson a "$(item ksail 1 "" "" 0)" '[$a]'
  jq -nc --argjson b "$(item platform 2 2026-11-01 "" 1)" '[$b]'
} >"$tmp/pages.json"

live() {
  set +e
  out=$(PATH="$tmp/bin:$PATH" FAKE_META="$tmp/meta.json" FAKE_PAGES="$tmp/pages.json" \
    FAKE_ARGS_LOG="$tmp/args.log" "$@" bash "$script" 2>&1)
  rc=$?
  set -e
}
live env
check "live pages are combined" 1 "$rc" "$out" "in_progress=2 missing-first-started=1 missing-blocked-since=1"

# The stub answers any query, so pin the parts of the live query a silent edit would break:
# the exact status filter, pagination through `$endCursor`, and the fields the checks read.
query_args=$(cat "$tmp/args.log" 2>/dev/null || true)
# shellcheck disable=SC2016 # The needles are literal GraphQL text, not shell expansions.
for needle in "q=status:\"${STATUS}\" is:open is:issue" 'after:$endCursor' \
  'pageInfo{hasNextPage endCursor}' 'name:"First started"' 'name:"Blocked since"' \
  'isArchived' 'issueDependenciesSummary{blockedBy}' 'labels(first:100){totalCount nodes{name}}'; do
  check "the live item query carries ${needle}" 0 0 "$query_args" "$needle"
done

# A read that printed nothing, or a null page among real ones, examined nothing: never clean.
: >"$tmp/no-pages.json"
live env FAKE_PAGES="$tmp/no-pages.json"
check "an item read with no pages is UNKNOWN" 2 "$rc" "$out" "pages are missing, null"
{
  jq -nc --argjson a "$(item ksail 1 2026-11-01 "" 0)" '[$a]'
  echo null
} >"$tmp/null-page.json"
live env FAKE_PAGES="$tmp/null-page.json"
check "a null page is UNKNOWN, not dropped" 2 "$rc" "$out" "pages are missing, null"
echo '[]' >"$tmp/empty-page.json"
live env FAKE_PAGES="$tmp/empty-page.json"
check "one empty page is a real empty column" 0 "$rc" "$out" "in_progress=0"
live env FAKE_META_FAIL=1
check "a failed control read is UNKNOWN" 2 "$rc" "$out" "board control read failed"
live env FAKE_ITEMS_FAIL=1
check "a failed item read is UNKNOWN" 2 "$rc" "$out" "In Progress item read failed"

# The board guide's column read (monorepo#5264). A filter on a plain status name matches nothing and
# returns 0 without an error, so the guide must prescribe the quoted wildcard and the two reads that
# tell an empty column from an unmatched name. The rule is cut out first; a cut that is empty or
# never meets its end line fails.
guide="${BOARD_GUIDE_FILE:-$here/../guides/issues-and-board.md}"
cut_rc=0
rule="$(awk '
  /^\*\*Read a column with a quoted wildcard/ { inside = 1 }
  inside && /^Project 5 uses the existing/    { ended = 1; exit }
  inside                                      { print }
  END                                         { exit !ended }
' "$guide")" || cut_rc=$?
check "the guide has the whole column-read rule" 0 "$cut_rc" "$rule" 'never by its plain name'
check "the rule says a plain name returns a silent zero" 0 0 "$rule" 'count of **0 with no error**'
check "the rule says to keep the quotes" 0 0 "$rule" 'Keep the quotes'
# One line, so a rewrap does not matter.
flat="$(tr '\n' ' ' <<<"$rule")"
# shellcheck disable=SC2016 # The backticks are literal guide text.
printf -v count_rule '%s%s' \
  'A **0 counts only when** the filter was the quoted form `"*<name>"`, `<name>` is ' \
  'the whole text after the emoji of an option that call returned, and `all` is above zero. Any other 0 is UNKNOWN'
check "the rule states when a zero counts" 0 0 "$flat" "$count_rule"
# The query is compared whole: a lost control, a commented line or an added plain filter all differ.
query="$(awk '/^```bash$/ { inside = 1; next } /^```$/ { inside = 0 } inside { print }' <<<"$rule")"
# No heredoc inside "$( )": bash 3.2 cannot parse one that holds a quote.
want="gh api graphql -f query='{organization(login:\"devantler-tech\"){projectV2(number:5){
  all:items{totalCount}
  status:field(name:\"Status\"){... on ProjectV2SingleSelectField{options{name}}}"
last=''
while IFS=: read -r alias name; do
  [ "$alias" != verifying ] || last="}}}'"
  want="${want}
  ${alias}:items(query:\"status:\\\"*${name}\\\" is:open is:issue -type:Epic\"){totalCount}${last}"
done <<'COLUMNS'
icebox:Icebox
backlog:Backlog
ready:Ready
progress:In Progress
review:In Review
merge:Ready to Merge
verifying:Verifying
COLUMNS
if [ "$query" = "$want" ]; then same=0; else same=1; fi
check "the query reads every column by quoted wildcard beside its controls" 0 "$same" "$query"

# --ready (monorepo#5725). It answers "what can I start?", so two mistakes matter: naming work that
# can't start, and printing an empty or short list for a board it did not read.
ok() { pass=$((pass + 1)); }
bad() {
  printf 'FAIL %s\n' "$*" >&2
  fail=$((fail + 1))
}

# card <repo> <number> <jq that changes it> — a startable issue, changed by the filter
card() {
  jq -n --arg r "$1" --argjson n "$2" '{isArchived: false, content: {number: $n, body: "text",
    createdAt: "2026-12-01T00:00:00Z", author: {__typename: "User", login: "devantler"},
    subIssuesSummary: {total: 0, completed: 0}, repository: {name: $r, isArchived: false}, issueType: {name: "Feature"},
    issueDependenciesSummary: {blockedBy: 0}, labels: {nodes: []},
    closedByPullRequestsReferences: {totalCount: 0}, issueFieldValues: {nodes: [{}, {name: "Medium", field: {name: "Priority"}}]}, parent: null}}' |
    jq "$3" | jq 'if .content.labels.nodes and .content.issueFieldValues.nodes then
      .content.labels.totalCount //= (.content.labels.nodes | length)
      | .content.issueFieldValues.totalCount //= (.content.issueFieldValues.nodes | length) else . end'
}
priority() { printf '.content.issueFieldValues.nodes = [{}, {name: "%s", field: {name: "Priority"}}]' "$1"; }
below() { printf '.content.parent = {number: 7, repository: {name: "platform"}, parent: {number: %s, repository: {name: "monorepo"}, parent: null}}' "$1"; }

# pull <repo> <number> <body> — an open pull request
pull() { jq -n --arg r "$1" --argjson n "$2" --arg b "$3" '{number: $n, body: $b, repository: {name: $r}}'; }
# ready_board <claims JSON> [pull requests JSON] — reads cards on stdin, writes the fixture
ready_board() {
  jq -s --argjson c "$1" --argjson p "${2:-[]}" '{options: ["📋 Backlog", "🫴 Ready", "🏃🏻‍♂️ In Progress", "🚀 Ready to Merge"], total: length, board: 500, items: ., claims: $c, pulls: $p, progress: {totalCount: 0, nodes: []}, loose: {totalCount: 0, nodes: []}}' >"$tmp/board.json"
}
out=""
rc=0
ready_run() {
  rc=0
  out=$(BOARD_READY_NOW=2026-12-27T12:00:00Z BOARD_READY_FIXTURE="$tmp/board.json" bash "$script" --ready "$@" 2>&1) || rc=$?
}
ready_expect() { # ready_expect <name> <exit code> <exact output>
  if [ "$rc" = "$2" ] && [ "$out" = "$3" ]; then ok; else bad "$1: exit $rc, wanted $2; output:
$out"; fi
}

# Ready 1. Order: growth and business before other work, then Priority, then the date the issue became
# Ready. An unknown date comes last. An issue without a Priority is listed at the end and not counted.
{
  card ksail 1 "$(priority Urgent)"
  card platform 2 "$(below 3934)"
  card platform 3 "$(below 4720) | $(priority High) | .rs = {date: \"2026-12-20\"}"
  card business-site 4 "$(priority High) | .rs = {date: \"2026-12-10\"}"
  card business-site 5 "$(priority High) | .content.createdAt = \"2026-01-01T00:00:00Z\"
    | .content.issueFieldValues.nodes += [{name: \"Low\", field: {name: \"Effort\"}}]"
  card business-site 6 '.content.issueType.name = "Chore"'
  card business-site 7 '.content.issueFieldValues.nodes = [{}]'
} | ready_board '[]'
ready_run
ready_expect "order" 0 "board-flow-fields: ready=7 startable=6 growth=1 business=3 blocked=0 has-pull-request=0 claimed=0 measuring=0 without-priority=1 unreadable=0 continuing=0
business High business-site#4 effort=- ready-since=2026-12-10
growth High platform#3 effort=- ready-since=2026-12-20
business High business-site#5 effort=Low ready-since=-
business Medium platform#2 effort=- ready-since=-
other Urgent ksail#1 effort=- ready-since=-
other Medium business-site#6 effort=- ready-since=-
refine - business-site#7 effort=- ready-since=-"

ready_run --limit 1
if [ "$rc" = 0 ] && [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 2 ]; then ok; else bad "limit: $out"; fi

# Ready 1b. A list that runs low says so, and filling it counts as one startable item, so a run is sent
# back for it. --limit does not hide the line. Twelve startable issues with three business ones, one of them
# growth, are enough; one less of any kind is not.
ready_run_min() { BOARD_READY_MIN=12 ready_run "$@"; }
: | ready_board '[]'
ready_run_min
ready_expect "refill an empty list" 0 "board-flow-fields: ready=0 startable=1 growth=0 business=0 blocked=0 has-pull-request=0 claimed=0 measuring=0 without-priority=0 unreadable=0 continuing=0
refill - startable=0/12 business=0/3 growth=0/1"

# A Ready issue outside the growth tree still counts as other work when the root has no room.
growth_root='{"nameWithOwner":"devantler-tech/monorepo","issue":{"number":4720,"subIssuesSummary":{"total":100}}}'
growth_line='growth-capacity - monorepo#4720 has 100 direct sub-issues (GitHub limit)'
refill_line='refill - startable=1/12 business=0/3 growth=0/1'
other_line='other Medium ksail#1 effort=- ready-since=-'
card ksail 1 . | ready_board '[]'
jq --argjson root "$growth_root" '.growthRoot = $root' "$tmp/board.json" >"$tmp/full-growth.json"
cp "$tmp/full-growth.json" "$tmp/board.json"
ready_run_min --limit 1
ready_expect "refill at the growth root limit" 0 "board-flow-fields: ready=1 startable=2 growth=0 business=0 blocked=0 has-pull-request=0 claimed=0 measuring=0 without-priority=0 unreadable=0 continuing=0
$refill_line
$growth_line
$other_line"
ready_run --limit 1
ready_expect "the growth root limit is reported only with refill" 0 "board-flow-fields: ready=1 startable=1 growth=0 business=0 blocked=0 has-pull-request=0 claimed=0 measuring=0 without-priority=0 unreadable=0 continuing=0
$other_line"
while IFS='|' read -r name change; do
  jq "$change" "$tmp/full-growth.json" >"$tmp/board.json"
  ready_run_min --limit 1
  ready_expect "$name" 0 "board-flow-fields: ready=1 startable=2 growth=0 business=0 blocked=0 has-pull-request=0 claimed=0 measuring=0 without-priority=0 unreadable=0 continuing=0
$refill_line
$other_line"
done <<'CAPACITY_CASES'
no growth root read|del(.growthRoot)
a different repository|.growthRoot.nameWithOwner = "elsewhere/monorepo"
a different issue|.growthRoot.issue.number = 9999
one free slot|.growthRoot.issue.subIssuesSummary.total = 99
an impossible count|.growthRoot.issue.subIssuesSummary.total = 101
a string count|.growthRoot.issue.subIssuesSummary.total = "100"
a malformed capacity object|.growthRoot.issue.subIssuesSummary = ["100"]
CAPACITY_CASES

# stocked <growth> <business> <other> — that many startable issues of each kind, and one without a Priority
stocked() {
  local i
  for ((i = 1; i <= $1; i++)); do card platform "10$i" "$(below 4720)"; done
  for ((i = 1; i <= $2; i++)); do card platform "20$i" "$(below 3934)"; done
  for ((i = 1; i <= $3; i++)); do card ksail "30$i" .; done
  card ksail 400 '.content.issueFieldValues.nodes = [{}]'
}
stocked 1 2 9 | ready_board '[]'
ready_run_min --limit 1
case "$rc:$out" in *refill*) bad "refill a full list: $out" ;; 0:*"startable=12 "*) ok ;; *) bad "full list: exit $rc $out" ;; esac
for stock in "1 2 8|startable=11/12 business=3/3 growth=1/1" "0 3 9|startable=12/12 business=3/3 growth=0/1" "1 1 10|startable=12/12 business=2/3 growth=1/1"; do
  # shellcheck disable=SC2086 # three numbers
  stocked ${stock%%|*} | ready_board '[]'
  ready_run_min --limit 1
  counted=${stock#*startable=}
  counted=$((${counted%%/*} + 1))
  case "$rc:$out" in 0:*" startable=$counted "*"refill - ${stock#*|}"*) ok ;; *) bad "refill ${stock}: exit $rc $out" ;; esac
done
BOARD_READY_MIN=a ready_run
if [ "$rc" = 2 ]; then ok; else bad "a minimum that is no number: exit $rc $out"; fi

# Ready 2. What can't be started is left out, each for its own reason, and counted.
{
  card ksail 1 '.content.issueDependenciesSummary.blockedBy = 1'
  card ksail 2 '.content.labels.nodes = [{name: "blocked"}]'
  card ksail 3 '.content.labels.nodes = [{name: "maintainer-ask"}]'
  card ksail 4 '.content.closedByPullRequestsReferences.totalCount = 1'
  card ksail 5 .
  card ksail 6 '.content.body = "**Delivered on:** 2026-12-20\n**Measure on:** 2027-01-20"'
  card ksail 7 '.isArchived = true'
  card ksail 8 '.content.repository.isArchived = true'
  card ksail 9 '.content.author = {__typename: "Bot", login: "renovate"}'
  card ksail 10 '.content.author = {__typename: "Bot", login: "dependabot"}'
} | ready_board '[{"id": "ksail#5", "at": "2026-12-27T10:00:01Z"}, {"id": "platform#6", "at": "2026-12-27T11:00:00Z"}]'
ready_run
ready_expect "left out" 0 "board-flow-fields: ready=6 startable=0 growth=0 business=0 blocked=3 has-pull-request=1 claimed=1 measuring=1 without-priority=0 unreadable=0 continuing=0"

# Ready 2b. An open issue without a column is in no list, so it is named, whatever --limit says. Archived
# ones and those of the dependency bots are not, and neither is one that can't be read.
loose() { printf '{"isArchived": %s, "content": {"number": %s, "repository": {"name": "%s", "isArchived": %s}, "author": {"__typename": "%s", "login": "%s"}}}' "$@"; }
card ksail 1 . | ready_board '[]'
jq --argjson l "[$(loose false 9 platform false User devantler), $(loose false 3 kturbine false Bot botantler-1),
  $(loose true 4 ksail false User devantler), $(loose false 5 ksail true User devantler),
  $(loose false 6 ksail false Bot renovate), {\"isArchived\": false, \"content\": null}]" '.loose = {totalCount: ($l | length), nodes: $l}' "$tmp/board.json" >"$tmp/loose.json"
mv "$tmp/loose.json" "$tmp/board.json"
ready_run --limit 1
ready_expect "without a column" 0 "board-flow-fields: ready=1 startable=1 growth=0 business=0 blocked=0 has-pull-request=0 claimed=0 measuring=0 without-priority=0 unreadable=0 continuing=0
other Medium ksail#1 effort=- ready-since=-
without a column, 5 of 6 read: kturbine#3 platform#9"
# GitHub hands out 100 at a time. When there are more, the line says so instead of looking complete.
jq '.loose.totalCount = 134' "$tmp/board.json" >"$tmp/loose.json"
mv "$tmp/loose.json" "$tmp/board.json"
ready_run
case "$rc:$out" in 0:*"
without a column, 5 of 134 read: kturbine#3 platform#9") ok ;; *) bad "cut list without a column: exit $rc $out" ;; esac
# A card that cannot be read is no proof that nothing is there, so it gets the line too.
jq '.loose = {totalCount: 1, nodes: [{isArchived: false, content: null}]}' "$tmp/board.json" >"$tmp/loose.json"
mv "$tmp/loose.json" "$tmp/board.json"
ready_run
case "$rc:$out" in 0:*"
without a column, 0 of 1 read") ok ;; *) bad "unreadable card without a column: exit $rc $out" ;; esac

# Ready 3. A due measurement can start, and so can an experiment nobody has delivered yet.
{
  card ksail 1 '.content.body = "**Delivered on:** 2026-11-20\n**Measure on:** 2026-12-27"'
  card ksail 2 '.content.body = "**Measure on:** 2027-01-20"'
} | ready_board '[]'
ready_run
case "$rc:$out" in 0:*"startable=2 "*"measuring=0 "*) ok ;; *) bad "measurement dates: $out" ;; esac

# Ready 4. A card that can't be read is UNKNOWN, but the others are still shown.
{
  card ksail 1 .
  card ksail 2 '.content = {}'
  card ksail 3 'del(.content.repository.isArchived)'
  card ksail 4 'del(.content.author)'
} | ready_board '[]'
ready_run
case "$rc:$out" in 2:*"unreadable=3"*"other Medium ksail#1 "*"UNKNOWN"*) ok ;; *) bad "unreadable card: exit $rc $out" ;; esac

# A claim older than two hours, a ghost author and a person called like a bot do not hide an issue.
{
  card ksail 1 .
  card ksail 2 '.content.author = null'
  card ksail 3 '.content.author.login = "renovate"'
} | ready_board '[{"id": "ksail#1", "at": "2026-12-27T10:00:00Z"}]'
ready_run
case "$rc:$out" in 0:*"startable=3 "*"claimed=0 "*) ok ;; *) bad "expired claim: exit $rc $out" ;; esac

# Date lines the date helper can't judge are UNKNOWN and named, never a reason to skip the issue.
while IFS='|' read -r name body; do
  card ksail 1 ".content.body = \"$body\"" | ready_board '[]'
  ready_run
  case "$rc:$out" in 2:*"measuring=0 without-priority=0 unreadable=1"*UNKNOWN*"ksail#1"*) ok ;; *) bad "$name: exit $rc $out" ;; esac
done <<'CASES'
an example in a code block|```\n**Delivered on:** 2026-12-20\n**Measure on:** 2027-01-20\n```
two dates|**Delivered on:** 2026-12-20\n**Measure on:** 2027-01-20\n\n**Measure on:** 2027-01-21
an impossible date|**Delivered on:** 2026-12-20\n**Measure on:** 2027-02-30
CASES
# A quoted line is not a date line, and an open sub-issue carries the delivery work.
{
  card ksail 1 '.content.body = "> **Measure on:** 2027-01-20"'
  card ksail 2 '.content.body = "**Measure on:** 2027-01-20" | .content.subIssuesSummary.total = 1'
} | ready_board '[]'
ready_run
case "$rc:$out" in 0:*"startable=1 "*"measuring=1 "*"ksail#1 "*) ok ;; *) bad "quoted date: exit $rc $out" ;; esac

# The number of programs a call starts doesn't grow with the number of dated cards: the agents' sandbox is
# slow at starting them, and the harness waits 90 seconds for this list (monorepo#5788).
mkdir "$tmp/counted"
for tool in jq awk tr sort paste grep sed cat date bash; do
  real=$(command -v "$tool")
  printf '#!%s\nprintf . >>"%s"\nexec "%s" "$@"\n' "$(command -v sh)" "$tmp/started" "$real" >"$tmp/counted/$tool"
  chmod +x "$tmp/counted/$tool"
done
started=""
for cards in 2 30; do
  for n in $(seq "$cards"); do
    card ksail "$n" '.content.body = "**Delivered on:** 2026-12-20\n**Measure on:** 2027-01-20"'
  done | ready_board '[]'
  : >"$tmp/started"
  PATH="$tmp/counted:$PATH" ready_run
  started="$started $(wc -c <"$tmp/started" | tr -d ' ')"
  case "$rc:$out" in 0:*"startable=0 "*"measuring=$cards "*) ok ;; *) bad "$cards dated cards: exit $rc $out" ;; esac
done
read -r few many <<<"$started"
if [ "$few" -gt 0 ] && [ "$few" = "$many" ]; then ok; else bad "2 dated cards start $few programs, 30 start $many"; fi

# An open pull request that says "Part of" an issue is started work, whatever repository it is in. One
# that only mentions the issue is named beside it. Numbers of other projects are neither.
{ for n in 1 2 3 4 5 6 7; do card ksail "$n" .; done; } | ready_board '[]' "$({
  pull ksail 91 $'Part of #1\r\n\nSee #5, siderolabs/ksail#6 and siderolabs/talos#7.'
  pull monorepo 92 $'Text\n\nFixes devantler-tech/ksail#2\nIt is not part of #7.'
  pull platform 93 'Part of [#3](https://github.com/devantler-tech/ksail/issues/3)'
  pull platform 94 'Part of https://github.com/devantler-tech/ksail/issues/4'
  pull platform 95 'After ksail#5 and #6, not ksail#61.'
} | jq -s .)"
ready_run --limit 0
expect_lines="other Medium ksail#5 effort=- ready-since=- mentioned-by=ksail#91,platform#95
other Medium ksail#6 effort=- ready-since=-
other Medium ksail#7 effort=- ready-since=-"
case "$rc:$out" in 0:*"startable=3 "*"has-pull-request=4 "*"unreadable=0 continuing=0
$expect_lines") ok ;; *) bad "pull requests: exit $rc $out" ;; esac

# A label or field list that was not read to its end can hide a `blocked` label or the priority.
{
  card ksail 1 '.content.labels.totalCount = 101'
  card ksail 2 '.content.issueFieldValues.totalCount = 101'
} | ready_board '[]'
ready_run
case "$rc:$out" in 2:*"startable=0 "*"unreadable=2"*) ok ;; *) bad "cut lists: exit $rc $out" ;; esac

# The board nests eight levels: the eighth parent still counts, and a ninth is an unread chain.
chain() { # chain <parents above the issue>, the last one the growth roadmap
  local up='{number: 4720, repository: {name: "monorepo"}, parent: null}' i
  for ((i = 1; i < $1; i++)); do up="{number: $i, repository: {name: \"ksail\"}, parent: $up}"; done
  printf '.content.parent = %s' "$up"
}
card ksail 1 "$(chain 8)" | ready_board '[]'
ready_run
case "$rc:$out" in 0:*"growth=1 "*) ok ;; *) bad "eighth parent: exit $rc $out" ;; esac
card ksail 1 "$(chain 9)" | ready_board '[]'
ready_run
case "$rc:$out" in 2:*"unreadable=1"*) ok ;; *) bad "ninth parent: exit $rc $out" ;; esac

# Ready 5. An empty column is a real answer. A read of the wrong shape is not.
printf '' | ready_board '[]'
ready_run
ready_expect "empty column" 0 "board-flow-fields: ready=0 startable=0 growth=0 business=0 blocked=0 has-pull-request=0 claimed=0 measuring=0 without-priority=0 unreadable=0 continuing=0"
good=$(cat "$tmp/board.json")
while IFS='|' read -r name change; do
  printf '%s' "$good" | jq "$change" >"$tmp/board.json"
  ready_run
  case "$rc:$out" in 2:*UNKNOWN*) ok ;; *) bad "$name: exit $rc $out" ;; esac
done <<'CASES'
a page is missing|.total = 3
the unfiltered board is empty|.board = 0
the unfiltered board was not read|del(.board)
no items|del(.items)
no claims|.claims = null
no pull requests read|del(.pulls)
no read of the issues without a column|del(.loose)
no count of the issues without a column|del(.loose.totalCount)
fewer without a column counted than read|.loose = {totalCount: 0, nodes: [{}]}
a claim without a time|.claims = [{id: "ksail#1"}]
no Ready status|.options = ["📋 Backlog", "🚀 Ready to Merge"]
two Ready statuses|.options += ["✅ Ready"]
CASES
if BOARD_READY_FIXTURE="$tmp/absent.json" bash "$script" --ready >/dev/null 2>&1; then bad "a missing fixture passed"; else ok; fi
for args in "--limit" "--limit x" "--limit 99999" "--all" "--summary"; do
  # shellcheck disable=SC2086 # each case is a list of words
  ready_run $args
  if [ "$rc" = 2 ]; then ok; else bad "arguments '$args' were accepted"; fi
done

# An unfinished issue counts only with a merged part, an unblocked card, and no active work.
progress_card() {
  local number="$1" filter="$2"
  card ksail "$number" '.content.timelineItems = {totalCount: 1, nodes: [{source: {__typename: "PullRequest",
    state: "MERGED", repository: {name: "ksail", owner: {login: "devantler-tech"}},
    body: ("Part of #" + (.content.number | tostring))}}]} | '"$filter"
}
card platform 18 . | ready_board '[{"id":"ksail#5","at":"2026-12-27T11:00:00Z"}]' '[{"number":91,"body":"Fixes #3","repository":{"name":"ksail"}}]'
{
  progress_card 1 '(.content.issueFieldValues.nodes[1].name = "High")'
  progress_card 2 .
  progress_card 3 .
  progress_card 4 '.content.issueDependenciesSummary.blockedBy = 1'
  progress_card 5 .
  progress_card 6 '.content.subIssuesSummary.total = 1'
  progress_card 7 '(.content.timelineItems.nodes[0].source.state = "OPEN")'
  progress_card 8 '(.content.timelineItems.nodes[0].source.body = "Fixes #8")'
  progress_card 9 '(.content.timelineItems.nodes[0].source.repository.owner.login = "elsewhere")'
} | jq -s '{totalCount: length, nodes: .}' >"$tmp/progress.json"
jq --slurpfile progress "$tmp/progress.json" '.progress = $progress[0]' "$tmp/board.json" >"$tmp/with-progress.json"
mv "$tmp/with-progress.json" "$tmp/board.json"
ready_run --limit 0
ready_expect "continue before starting" 0 "board-flow-fields: ready=1 startable=1 growth=0 business=0 blocked=0 has-pull-request=0 claimed=0 measuring=0 without-priority=0 unreadable=0 continuing=2
continue High ksail#1
continue Medium ksail#2
other Medium platform#18 effort=- ready-since=-"
# GitHub hands out the last 100 mentions. A merged part among them still settles it, and without one only
# that card is unreadable: the list has to survive an issue that many pull requests mention.
jq '.progress.nodes[0].content.timelineItems.totalCount = 101
  | .progress.nodes[1].content.timelineItems.nodes[0].source.body = "Part of #98, [#2](https://github.com/devantler-tech/ksail/issues/2) and #97, see #8."' "$tmp/board.json" >"$tmp/busy-progress.json"
mv "$tmp/busy-progress.json" "$tmp/board.json"
ready_run --limit 1
case "$rc:$out" in 0:*"unreadable=0 continuing=2
continue High ksail#1
continue Medium ksail#2
other Medium platform#18 "*) ok ;; *) bad "busy issue and a line with several issues: exit $rc $out" ;; esac
jq '.progress.nodes[0].content.timelineItems.nodes[0].source.body = "See #1"' "$tmp/board.json" >"$tmp/partial-progress.json"
mv "$tmp/partial-progress.json" "$tmp/board.json"
ready_run
case "$rc:$out" in 2:*"unreadable=1 continuing=1
continue Medium ksail#2"*UNKNOWN*) ok ;; *) bad "partial continuation history: exit $rc $out" ;; esac

# Ready 6. The live path: a failed read at any request is UNKNOWN.
mkdir "$tmp/ready-bin"
cat >"$tmp/ready-bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in *'field(name:"Status")'*) step=1 ;; *'timelineItems(last:100'*) step=5 ;; *'items(first:100'*) step=2 ;; *'search(query'*) step=3 ;; *) step=4 ;; esac
[ "$step" = "${GH_FAIL_AT:-0}" ] && exit 1
none='{"totalCount":0,"nodes":[]}'
root=null
if [[ "$*" == *'growthRoot:repository'* ]]; then
  if [ "${GH_FAIL_GROWTH:-0}" = 1 ]; then echo 'growth capacity unavailable' >&2; exit 1; fi
  root=${GH_GROWTH_ROOT:-null}
fi
case "$step" in
1) echo "{\"board\":${GH_BOARD:-500},\"options\":[\"🫴 Ready\",\"🏃🏻‍♂️ In Progress\"],\"loose\":${GH_LOOSE:-$none},\"growthRoot\":$root}" ;;
2) cat "$GH_ITEMS" ;;
3) cat "$GH_PULLS" ;;
4) echo "[{\"id\":\"ksail#1\",\"at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}]" ;;
5) if [ -n "${GH_PROGRESS:-}" ]; then cat "$GH_PROGRESS"; else echo "$none"; fi ;;
esac
GH
chmod +x "$tmp/ready-bin/gh"
jq -n --argjson p "$(pull ksail 9 "Text")" '{issueCount: 1, nodes: [$p]}' >"$tmp/pulls.json"
{
  card ksail 1 .
  card ksail 2 .
} | jq -s '{totalCount: 2, nodes: .}' >"$tmp/items.json"
ready_live() {
  rc=0
  out=$(GH_ITEMS="$tmp/items.json" GH_PULLS="$tmp/${GH_PULLS_FILE:-pulls}.json" GH_FAIL_AT="$1" PATH="$tmp/ready-bin:$PATH" bash "$script" --ready 2>&1) || rc=$?
}
ready_live 0
case "$rc:$out" in 0:*"startable=1 "*"claimed=1 "*"ksail#2 "*) ok ;; *) bad "live read: exit $rc $out" ;; esac
BOARD_READY_MIN=12 GH_GROWTH_ROOT="$growth_root" ready_live 0
case "$rc:$out" in 0:*"$growth_line"*"ksail#2 "*) ok ;; *) bad "live growth limit: exit $rc $out" ;; esac
BOARD_READY_MIN=12 GH_GROWTH_ROOT="$growth_root" GH_FAIL_GROWTH=1 ready_live 0
case "$rc:$out" in
  *"$growth_line"*|*"growth capacity unavailable"*) bad "unexpected growth read output: exit $rc $out" ;;
  0:*"refill - startable=1/12"*"ksail#2 "*) ok ;;
  *) bad "optional growth read: exit $rc $out" ;;
esac
# Body data on GitHub can be larger than one process argument even for a complete page.
progress_card 10 '.content.timelineItems.nodes[0].source.body += ("\n" + ("x" * 140000))' |
  jq -s '{totalCount: length, nodes: .}' >"$tmp/large-progress.json"
GH_PROGRESS="$tmp/large-progress.json" ready_live 0
case "$rc:$out" in 0:*"continuing=1"*"continue Medium ksail#10"*) ok ;; *) bad "large progress page: exit $rc $out" ;; esac
for step in 1 2 3 4 5; do
  ready_live "$step"
  case "$rc:$out" in 2:*UNKNOWN*) ok ;; *) bad "failed request $step: exit $rc $out" ;; esac
done
GH_LOOSE='{"totalCount":1,"nodes":[{"isArchived":false,"content":{"number":7,"repository":{"name":"ksail","isArchived":false},"author":{"__typename":"User","login":"devantler"}}}]}' ready_live 0
case "$rc:$out" in 0:*"startable=1 "*"
without a column: ksail#7") ok ;; *) bad "live issue without a column: exit $rc $out" ;; esac
GH_LOOSE=null ready_live 0
case "$rc:$out" in 2:*UNKNOWN*) ok ;; *) bad "issues without a column not read: exit $rc $out" ;; esac

# An empty Ready read counts only beside a board that has items.
echo '{"totalCount": 0, "nodes": []}' >"$tmp/items.json"
ready_live 0
case "$rc:$out" in 0:*"ready=0 "*) ok ;; *) bad "empty live column: exit $rc $out" ;; esac
GH_BOARD=0 ready_live 0
case "$rc:$out" in 2:*UNKNOWN*) ok ;; *) bad "empty live board: exit $rc $out" ;; esac
# The same holds for the open pull requests: none, or fewer than GitHub counted, is a failed read.
echo '{"issueCount": 0, "nodes": []}' >"$tmp/none.json"
jq '.issueCount = 2' "$tmp/pulls.json" >"$tmp/cut.json"
for pulls in none cut; do
  GH_PULLS_FILE=$pulls ready_live 0
  case "$rc:$out" in 2:*UNKNOWN*) ok ;; *) bad "pull request read $pulls: exit $rc $out" ;; esac
done

if bash "$script" --limit 3 >/dev/null 2>&1; then bad "--limit without --ready was accepted"; else ok; fi
echo "board-flow-fields.test.sh: ${pass} passed, ${fail} failed"
completed=1
[ "$fail" -eq 0 ]
