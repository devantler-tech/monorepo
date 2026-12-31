#!/usr/bin/env bash
# test-inputs: .github/ISSUE_TEMPLATE/** .github/workflows/maintainer-ask-urgent.yaml
# Self-test for maintainer-asks.sh, against a stub gh that serves fixtures and records every call:
#   1. check reports an incomplete ask, an ask from another account and every private-content marker,
#      by number and kind, never the text itself, and writes nothing;
#   2. a failed or partial read is UNKNOWN, never a clean result;
#   3. only the maintainer's own unquoted words answer an ask;
#   4. urgent delivery keeps its daily cap, never notifies twice and never sends an incomplete ask;
#   5. the urgent workflow holds only what it needs, and no local issue form hides the shared ones.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$root/.claude/scripts/maintainer-asks.sh"
urgent_wf="$root/.github/workflows/maintainer-ask-urgent.yaml"
tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "maintainer-asks.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT

command -v jq >/dev/null || {
  echo "maintainer-asks.test.sh: jq is required" >&2
  exit 1
}
command -v yq >/dev/null || {
  echo "maintainer-asks.test.sh: yq is required" >&2
  exit 1
}

fails=0
# Reports a passing fixture assertion.
pass() { echo "  ok   $1"; }
# Records an assertion failure without stopping the remaining cases.
bad() {
  echo "  FAIL $1" >&2
  fails=$((fails + 1))
}

repo=example-org/example-repo
api="repos/$repo"
bin="$tmp/bin"
mkdir -p "$bin"
export GH_STUB_FIX="$tmp/fix" GH_STUB_LOG="$tmp/gh.log" GH_STUB_DIR="$tmp/stub"

cat >"$bin/gh" <<'STUB'
#!/usr/bin/env bash
# Serves a GET from the fixture named after its path and records every call as one line. A GET with
# no fixture fails, as an unreachable API would. Writes answer with a fixture when one exists.
set -eo pipefail
# Maps an API path to the fixture filename used by this stub process.
key() { printf '%s' "$1" | tr '/?&=:' '_____'; }
[ "${1:-}" = api ] || { echo "gh stub: only gh api is expected: $*" >&2; exit 1; }
shift
method=GET path="" input="" fields=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --paginate) shift ;;
    -X | --method) method=$2; shift 2 ;;
    --input) input=$2; shift 2 ;;
    -f | -F) fields="$fields $2"; shift 2 ;;
    -*) echo "gh stub: unexpected flag $1" >&2; exit 1 ;;
    *) path=$1; shift ;;
  esac
done
printf '%s %s%s\n' "$method" "$path" "$fields" >>"$GH_STUB_LOG"
response="$GH_STUB_FIX/$method$(key "$path").json"
case "$method" in
  GET)
    [ -f "$response" ] || { echo "gh stub: HTTP 502 for $path" >&2; exit 1; }
    cat "$response"
    ;;
  POST)
    if [ -n "$input" ]; then cp "$input" "$GH_STUB_DIR/payload.json"; fi
    if [[ "$path" = */assignees ]] && [ -f "$response" ]; then
      cp "$response" "$GH_STUB_FIX/GET$(key "${path%/assignees}").json"
    elif [[ "$path" = */labels ]]; then
      current="$GH_STUB_FIX/GET$(key "${path%/labels}").json"
      if [ -f "$current" ]; then
        jq --arg label "${fields# labels[]=}" '.labels += [{name:$label}]' "$current" >"$current.new"
        mv "$current.new" "$current"
      fi
    fi
    if [ -f "$response" ]; then cat "$response"; else echo '{"number": 900, "assignees": [{"login": "devantler"}]}'; fi
    ;;
  *) echo '{}' ;;
esac
STUB
chmod +x "$bin/gh"

# Uses the same path encoding as the stub when the harness writes a response fixture.
key() { printf '%s' "$1" | tr '/?&=:' '_____'; }
# Writes stdin as the response to METHOD PATH.
fixture() { cat >"$GH_STUB_FIX/$1$(key "$2").json"; }

# Clears prior fixtures, captured payloads and calls so every case observes only its own requests.
reset_case() {
  rm -rf "$GH_STUB_FIX" "$GH_STUB_DIR" "$GH_STUB_LOG"
  mkdir -p "$GH_STUB_FIX" "$GH_STUB_DIR"
  : >"$GH_STUB_LOG"
  for comment_parent in 10 11 12 13 14 15 16 17 18 19 20 21 800 801 850 900; do
    printf '[]\n' | fixture GET "$api/issues/$comment_parent/comments?per_page=100"
  done
}

rc=0
# Runs the real helper against the local stub and retains stdout, stderr and exit status.
run() {
  rc=0
  env -u GITHUB_REPOSITORY PATH="$bin:$PATH" "$BASH" "$script" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
}

# Compares the helper's captured status with the status expected for this fixture.
expect_rc() {
  if [ "$rc" = "$1" ]; then pass "$2: exit $1"; else bad "$2: exit $rc, expected $1: $(cat "$tmp/err")"; fi
}
# Requires an exact text fragment in a captured file.
expect_in() {
  if grep -Fq -- "$2" "$1"; then pass "$3"; else bad "$3: '$2' is not in $(basename "$1")"; fi
}
# Rejects an exact text fragment in a captured file.
expect_not_in() {
  if grep -Fq -- "$2" "$1"; then bad "$3: '$2' is in $(basename "$1")"; else pass "$3"; fi
}
# Verifies that a preview or refusal made no mutating GitHub API call.
expect_no_writes() {
  if grep -Eq '^(POST|PATCH|DELETE) ' "$GH_STUB_LOG"; then bad "$1: a write was made: $(grep -E '^(POST|PATCH|DELETE) ' "$GH_STUB_LOG")"; else pass "$1"; fi
}
# An issue as the REST API lists it: number, author, title, body.
issue() {
  jq -n --argjson n "$1" --arg login "$2" --arg title "$3" --arg body "$4" '{
    number: $n, html_url: "https://github.com/example-org/example-repo/issues/\($n)", title: $title,
    body: $body, user: {login: $login}, state: "open", labels: [{name: "maintainer-ask"}], assignees: [], created_at:"2026-10-01T00:00:00Z"}'
}
complete_body='> 🤖 Generated by the Agentic Engineer

### Question

Should the nightly backup keep 30 days instead of 14?

### Options

A. Keep 30 days.
B. Stay at 14 days.

### Recommendation

A, so a restore from a month back stays possible.

### If unanswered

The backup stays at 14 days.'
second_body='### Question

Shall the old status page be retired?

### Options

A. Retire it.
B. Keep it.

### Recommendation

A.

### If unanswered

It stays up.'
# The issue form writes CRLF line ends and "_No response_" for a field left empty.
incomplete_body="$(printf '### Question\r\n\r\nShall we rename the cluster?\r\n\r\n### Options\r\n\r\nA. Rename.\r\nB. Keep the name.\r\n\r\n### If unanswered\r\n\r\n_No response_\r\n')"

asks_path="$api/issues?state=open&labels=maintainer-ask&per_page=100"

# Two pages of complete asks, as gh --paginate prints them, plus a pull request the listing returns.
complete_asks() {
  jq -s . <(issue 10 devantler "🙋 Ask: Keep 30 days of backups" "$complete_body")
  jq -s '. + [.[0] | .number = 14 | .pull_request = {}]' <(issue 11 devantler "🙋 Ask: Retire the status page" "$second_body")
}
echo "check: the asks' shape and who filed them"
reset_case
complete_asks | fixture GET "$asks_path"
run check --repo "$repo"
expect_rc 0 "complete asks are clean"
expect_in "$tmp/out" "CLEAN: 2 open ask(s) checked" "the clean result says how many asks it read, across pages"
expect_no_writes "check is read only"

reset_case
{
  issue 10 'botantler-1[bot]' "🙋 Ask: Rehearse a restore" "$complete_body"
  issue 12 devantler "🙋 Ask: Rename the cluster" "$incomplete_body"
  issue 13 someone-else "🙋 Ask: Send me the keys" "$complete_body"
} | jq -s . | fixture GET "$asks_path"
run check --repo "$repo"
expect_rc 1 "an incomplete or untrusted ask is a finding"
expect_in "$tmp/err" "MISSING-SECTION #12 Recommendation" "a missing section is named"
expect_in "$tmp/err" "MISSING-SECTION #12 If unanswered" "an empty form field counts as missing"
expect_not_in "$tmp/err" "MISSING-SECTION #10" "a registered App's complete ask is accepted"
expect_in "$tmp/err" "UNTRUSTED-ASK #13" "another account's ask is named by number"
expect_not_in "$tmp/err" "Send me the keys" "another account's text is never repeated"
expect_not_in "$tmp/out" "CLEAN" "a finding is never reported clean"

reset_case
{
  issue 10 devantler "📤 Share: Fail in CI" "$complete_body"
  issue 11 devantler "📣 Announcement: A new release" "$second_body"
  issue 12 devantler "Approve the new terms" "$complete_body"
  issue 13 devantler "🙋 Rename the cluster" "$second_body"
} | jq -s . | fixture GET "$asks_path"
run check --repo "$repo"
expect_rc 1 "an ask without its kind is a finding"
expect_in "$tmp/err" "MISSING-KIND #12" "a title without a kind is named"
expect_in "$tmp/err" "MISSING-KIND #13" "the emoji alone is not enough"
expect_not_in "$tmp/err" "MISSING-KIND #10" "a share ask has its own kind"
expect_not_in "$tmp/err" "MISSING-KIND #11" "an announcement has its own kind"

reset_case
printf '[]\n' | fixture GET "$asks_path"
run check --repo "$repo"
expect_rc 0 "no open ask is clean"

echo "check: a bad read is UNKNOWN"
reset_case
run check --repo "$repo"
expect_rc 2 "a failed read is UNKNOWN"
expect_not_in "$tmp/out" "CLEAN" "a failed read is never reported clean"
for broken in '' '{"message":"Not Found"}' '[1]'; do
  reset_case
  printf '%s' "$broken" | fixture GET "$asks_path"
  run check --repo "$repo"
  expect_rc 2 "an unexpected response is UNKNOWN: '$broken'"
done
for missing in number title user html_url body state labels assignees created_at; do
  reset_case
  issue 10 devantler "🙋 Ask: Keep 30 days of backups" "$complete_body" |
    jq --arg field "$missing" 'del(.[$field])' | jq -s . | fixture GET "$asks_path"
  run check --repo "$repo"
  expect_rc 2 "an ask without $missing is UNKNOWN"
done
for args in "" "send" "check --repo" "check --repo nonsense" "urgent --bogus"; do
  # shellcheck disable=SC2086 # Split on purpose: each entry is an argument list.
  run $args
  expect_rc 2 "a usage error is refused: '$args'"
done

echo "check: every private-content marker"
# Serves one ask whose Question carries the line $1, then checks it.
check_line() {
  reset_case
  issue 10 devantler "🙋 Ask: Keep 30 days of backups" "${complete_body/Should the nightly/$1
Should the nightly}" | jq -s . | fixture GET "$asks_path"
  run check --repo "$repo"
}
# Each value is assembled here, so this file holds no address, number or token of its own.
token="ghp_$(printf 'x%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36)"
while IFS='|' read -r kind line; do
  [ -n "$kind" ] || continue
  check_line "$line"
  expect_rc 1 "$kind is caught"
  expect_in "$tmp/err" "#10:6: private-content: $kind" "$kind is reported by ask, line and kind"
  expect_not_in "$tmp/err" "$line" "$kind is reported without its text"
done <<EOF
ip-address|The node answers at $(printf '%s.%s.%s.%s' 198 51 100 7).
email-address|Write to $(printf '%s@%s' someone example.invalid) for access.
phone-number|Call $(printf '+%s %s' 45 '00 00 00 00') when it breaks.
phone-number|Call $(printf '%s %s %s %s' 00 00 00 00) when it breaks.
phone-number|Call $(printf '%s' 00000000) when it breaks.
phone-number|Call $(printf '%s %s' 0000 0000) when it breaks.
phone-number|Call $(printf '(%s) %s-%s' 000 000 0000) when it breaks.
phone-number|Call $(printf '%s-%s-%s' 000 000 0000) when it breaks.
phone-number|Call $(printf '%s' 0000000000) when it breaks.
phone-number|Set phone=$(printf '%s' 0000000000) on the form.
phone-number|Call _$(printf '%s' 0000000000)_ when it breaks.
phone-number|Call https://example.invalid/call/$(printf '%s' 00000000) when it breaks.
phone-number|See https://github.com/example-org/example-repo/issues/1?phone=$(printf '%s' 0000000000) for it.
money|The cluster costs $(printf '%s %s' 120 kr) a month.
credential|The token is ${token}.
armoured-block|$(printf '%s%s' '-----' 'BEGIN PGP PRIVATE KEY BLOCK-----')
armoured-block|$(printf '%s%s' '-----' 'BEGIN OPENSSH PRIVATE KEY-----')
armoured-block|  $(printf '%s%s' '-----' 'begin certificate-----')
credential-assignment|Set token=$(printf '%s%s' supersecret value) in the config.
credential-assignment|Send it with Authorization: Bearer $(printf '%s%s' abcdefghij klmnopqrstuvwxyz).
private-hostname|The app reads from postgres.database.svc on start.
private-hostname|It runs on $(printf '%s.%s' build internal) now.
spend-heading|## Money
spend-wording|Cloud spend increased substantially after the migration.
spend-wording|Cloud costs decreased substantially after the migration.
money|The new plan is $(printf '%s %s' DKK 1200) a year.
ipv6-address|The VPN gateway is fd12:3456:789a::1 now.
ipv6-address|The VPN gateway is ::1 now.
ipv6-address|The VPN gateway is 2001:db8:85a3:0:0:8a2e:370:7334 now.
EOF
for safe in \
  "It ran at 06:17:00 on 2026-10-24." \
  "See https://github.com/example-org/example-repo/issues/1#issuecomment-1234567890 for the result." \
  "Version v1.2.3 is out."; do
  check_line "$safe"
  expect_rc 0 "ordinary text passes: $safe"
done
reset_case
issue 10 devantler "🙋 Ask: May the nodes at $(printf '%s.%s.%s.%s' 198 51 100 7) stop" "$complete_body" |
  jq -s . | fixture GET "$asks_path"
run check --repo "$repo"
expect_rc 1 "a private detail in the title is caught"

reset_case
issue 10 devantler "🙋 Ask: Keep 30 days of backups" "$complete_body

## Notes

Cloud spend rose." |
  jq -s . | fixture GET "$asks_path"
run check --repo "$repo"
expect_rc 1 "private content outside the four sections is caught too"

# Converts workflow YAML to JSON for structural assertions.
as_json() { yq -o=json '.' "$1"; }
# GitHub shows the organization's shared issue forms only in a repository with no issue templates of
# its own, so one local form would hide all of them. Asks are filed through the API, so none is needed.
if [ -e "$root/.github/ISSUE_TEMPLATE" ]; then
  bad "a local .github/ISSUE_TEMPLATE would hide the organization's shared issue forms"
else
  pass "the repository keeps the organization's shared issue forms"
fi
# Compares a compact JSON projection with its expected workflow configuration.
expect_json() {
  local actual
  actual="$(jq -c "$2" "$1")"
  if [ "$actual" = "$3" ]; then pass "$4"; else bad "$4: $2 is $actual, expected $3"; fi
}
echo "urgent: durable global cap, answered suppression and retry safety"
urgent_setup() {
  reset_case
  issue 10 devantler "🙋 Ask: Keep 30 days of backups" "$complete_body" |
    jq '.labels += [{name:"maintainer-ask-urgent"}]' >"$tmp/urgent.json"
  jq -s . "$tmp/urgent.json" | fixture GET "$asks_path"
  fixture GET "$api/issues/10" <"$tmp/urgent.json"
  jq '.assignees=[{login:"devantler"}]' "$tmp/urgent.json" | fixture POST "$api/issues/10/assignees"
  printf '[]\n' | fixture GET "$api/issues/events?per_page=100"
}
urgent_setup
run urgent --repo "$repo" --dry-run
expect_rc 0 "urgent preview"
expect_in "$tmp/out" "WOULD-ASSIGN #10" "urgent preview identifies the pending ask"
expect_no_writes "urgent preview is read only"

reset_case
{
  issue 10 'botantler-1[bot]' "🙋 Ask: Rehearse a restore" "$complete_body"
  issue 11 'botantler-2[bot]' "🙋 Ask: Retire the status page" "$complete_body"
} | jq -s 'map(.labels += [{name:"maintainer-ask-urgent"}])' | fixture GET "$asks_path"
run urgent --repo "$repo"
expect_rc 0 "registered App asks never notify him"
expect_in "$tmp/out" "NO-URGENT-ASKS" "neither registered App enters urgent delivery"
expect_no_writes "registered Apps cannot trigger urgent assignment"

urgent_setup
run urgent --repo "$repo"
expect_rc 0 "a complete unanswered urgent ask is delivered"
expect_in "$GH_STUB_LOG" "POST $api/issues/10/assignees assignees[]=devantler" "urgent delivery assigns the maintainer"
expect_in "$tmp/out" "DELIVERED #10" "successful urgent delivery is reported"

urgent_setup
jq -s . <(for n in 10 11 12 13; do
  jq --argjson n "$n" '.number=$n' "$tmp/urgent.json"
done) | fixture GET "$asks_path"
for n in 11 12 13; do
  jq --argjson n "$n" '.number=$n' "$tmp/urgent.json" | fixture GET "$api/issues/$n"
  jq --argjson n "$n" '.number=$n | .assignees=[{login:"devantler"}]' "$tmp/urgent.json" | fixture POST "$api/issues/$n/assignees"
done
run urgent --repo "$repo"
expect_rc 0 "a burst drains the whole queue"
if [ "$(grep -cE '^POST .*/assignees ' "$GH_STUB_LOG")" = 3 ]; then pass "one run sends exactly three urgent assignments"; else bad "urgent burst exceeded or missed the cap"; fi
expect_in "$tmp/out" "CAP-DELAYED #13" "the fourth queued ask waits, marked as delayed"

for missing in id event created_at actor assigner assignee issue; do
  urgent_setup
  jq -n --arg date "$(date -u +%Y-%m-%d)" --arg missing "$missing" \
    '[{id:1,event:"assigned",created_at:($date+"T00:00:00Z"),actor:{login:"devantler"},assigner:{login:"github-actions[bot]"},
      assignee:{login:"devantler"},issue:{number:100}} | del(.[$missing])]' |
    fixture GET "$api/issues/events?per_page=100"
  run urgent --repo "$repo"
  expect_rc 2 "missing event $missing is UNKNOWN"
  expect_in "$tmp/err" "UNKNOWN" "missing event $missing fails for incomplete evidence"
  expect_no_writes "incomplete assignment history never sends"
done

urgent_setup
today="$(date -u +%Y-%m-%d)"
jq -n --arg date "$today" '[range(1;4) | {id:.,event:"assigned",created_at:($date+"T00:00:00Z"),
  actor:{login:"devantler"},assigner:{login:"github-actions[bot]"},assignee:{login:"devantler"},issue:{number:(100+.)}}]' |
  fixture GET "$api/issues/events?per_page=100"
run urgent --repo "$repo"
expect_rc 0 "three prior notifications consume the global daily cap"
expect_in "$tmp/out" "CAP-DELAYED #10" "the fourth urgent ask stays pending"
expect_not_in "$GH_STUB_LOG" "POST $api/issues/10/assignees" "the fourth ask is never assigned"
expect_in "$GH_STUB_LOG" "POST $api/issues/10/labels" "cap delay is visible"

urgent_setup
jq -n --arg date "$today" '[{id:1,event:"assigned",created_at:($date+"T00:00:00Z"),
  actor:{login:"devantler"},assigner:{login:"github-actions[bot]"},assignee:{login:"devantler"},issue:{number:10}}]' |
  fixture GET "$api/issues/events?per_page=100"
run urgent --repo "$repo"
expect_rc 0 "an assignment event survives a missing delivered marker"
expect_in "$tmp/out" "ALREADY-DELIVERED #10" "retry reconciles the durable bot assignment"
expect_not_in "$GH_STUB_LOG" "POST $api/issues/10/assignees" "retry never assigns twice"

urgent_setup
jq -n '[{id:1,user:{login:"devantler"},body:"B"}]' | fixture GET "$api/issues/10/comments?per_page=100"
run urgent --repo "$repo"
expect_rc 0 "answered urgent ask"
expect_in "$tmp/out" "NO-URGENT-ASKS" "answered urgent asks are suppressed"
expect_no_writes "answered urgent asks send nothing"

for missing in state labels assignees created_at; do
  urgent_setup
  jq --arg field "$missing" 'del(.[$field])' "$tmp/urgent.json" | jq -s . | fixture GET "$asks_path"
  run urgent --repo "$repo"
  expect_rc 2 "missing urgent $missing is UNKNOWN"
  expect_no_writes "incomplete urgent read never sends"
done

urgent_setup
jq '.assignees=[{login:"devantler"}]' "$tmp/urgent.json" | fixture GET "$api/issues/10"
run urgent --repo "$repo"
expect_rc 2 "pre-existing assignment without a bot delivery is unproven"
expect_no_writes "an unproven assignment is never toggled to notify again"

for unproven_kind in assignment marker; do
  urgent_setup
  jq --arg kind "$unproven_kind" 'if $kind=="assignment" then .assignees=[{login:"devantler"}]
    else .labels += [{name:"maintainer-ask-delivered"}] end' "$tmp/urgent.json" >"$tmp/unproven.json"
  fixture GET "$api/issues/10" <"$tmp/unproven.json"
  jq -s . "$tmp/unproven.json" <(for n in 11 12 13 14; do
    jq --argjson n "$n" '.number=$n' "$tmp/urgent.json"
  done) | fixture GET "$asks_path"
  for n in 11 12 13 14; do
    jq --argjson n "$n" '.number=$n' "$tmp/urgent.json" | fixture GET "$api/issues/$n"
    jq --argjson n "$n" '.number=$n | .assignees=[{login:"devantler"}]' "$tmp/urgent.json" | fixture POST "$api/issues/$n/assignees"
  done
  run urgent --repo "$repo"
  expect_rc 2 "an unproven $unproven_kind keeps the completed sweep UNKNOWN"
  expect_in "$tmp/err" "UNPROVEN #10" "the unproven $unproven_kind is identified"
  expect_in "$tmp/err" "UNKNOWN" "the unproven $unproven_kind is not reported clean"
  expect_not_in "$GH_STUB_LOG" "POST $api/issues/10/assignees" "the unproven $unproven_kind is not resent"
  expect_not_in "$GH_STUB_LOG" "DELETE " "the unproven $unproven_kind is not toggled"
  if [ "$(grep -cE '^POST .*/assignees ' "$GH_STUB_LOG")" = 3 ]; then pass "later asks retain the three-delivery cap"; else bad "the unproven $unproven_kind blocked or changed later deliveries"; fi
  expect_in "$tmp/out" "DELIVERED #11" "a later eligible ask is delivered after the unproven $unproven_kind"
  expect_in "$tmp/out" "CAP-DELAYED #14" "overflow remains cap-delayed after the unproven $unproven_kind"
done

echo "urgent: only his own unquoted words answer an ask"
# Runs an urgent preview with one comment from login $1 with body $2.
urgent_reply() {
  urgent_setup
  jq -n --arg login "$1" --arg body "$2" '[{id:1,user:{login:$login},body:$body}]' |
    fixture GET "$api/issues/10/comments?per_page=100"
  run urgent --repo "$repo" --dry-run
}
urgent_reply devantler "Yes, do it."
expect_in "$tmp/out" "NO-URGENT-ASKS" "his own prose answers"
# shellcheck disable=SC2016 # Literal Markdown fences are fixture data.
while IFS='|' read -r login body; do
  [ -n "$login" ] || continue
  body="$(printf '%b' "$body")"
  urgent_reply "$login" "$body"
  expect_in "$tmp/out" "WOULD-ASSIGN #10" "this answers nothing: $login ${body%%$'\n'*}"
done <<'EOF'
someone-else|Yes, do it.
botantler-1[bot]|Yes, do it.
devantler|> 🤖 Generated by the Agentic Engineer\n\nChecked again.
devantler|🤖 Generated by the Agent Improver\n\nChecked again.
devantler|@codex review
devantler|> Yes, do it.
devantler|```\nYes, do it.\n```
devantler|````\n```\nYes, do it.\n````
EOF

urgent_setup
jq --arg body "$incomplete_body" '.body=$body' "$tmp/urgent.json" >"$tmp/incomplete.json"
fixture GET "$api/issues/10" <"$tmp/incomplete.json"
run urgent --repo "$repo"
expect_rc 2 "an incomplete urgent ask is refused"
expect_no_writes "an incomplete urgent ask is never sent"

echo "the urgent workflow"
as_json "$urgent_wf" >"$tmp/urgent-wf.json"
expect_json "$tmp/urgent-wf.json" '[.permissions, .jobs.urgent.permissions]' '[{},{"contents":"read","issues":"write"}]' "the workflow holds only what it needs"
expect_json "$tmp/urgent-wf.json" '[.jobs.urgent.steps[].run // empty | test("maintainer-asks\\.sh \"\\$\\{args")] | any' 'true' "the workflow runs the helper"
expect_json "$tmp/urgent-wf.json" '[.jobs[].steps[].run // empty | test("\\$\\{\\{")] | any' 'false' "the workflow splices no expression into a script"
expect_json "$tmp/urgent-wf.json" '[.jobs[].steps[].uses // empty | test("^[^@]+@[0-9a-f]{40}$")] | all' 'true' "the workflow pins every action to a full commit"
expect_json "$tmp/urgent-wf.json" '.concurrency."cancel-in-progress"' 'false' "a running sweep is never cancelled"
expect_not_in "$urgent_wf" "secrets." "the workflow uses only its own token"

if [ "$fails" -ne 0 ]; then
  echo "maintainer-asks.test.sh: $fails assertion(s) failed" >&2
  exit 1
fi
echo "maintainer-asks.test.sh: all assertions passed"
completed=1
