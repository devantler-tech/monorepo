#!/usr/bin/env bash
# test-inputs: .claude/scripts/go-helper-build.sh .claude/scripts/issue-body-references-go/**
# test-inputs: .github/workflows/ci.yaml
# delivered-open-candidates.test.sh — RED/GREEN coverage for delivered-open-candidates.sh
# (monorepo#2967).
#
# Hermetic: every API call goes through the DELIVERED_OPEN_GH seam to a stub that serves fixtures
# written here, so gh is never invoked. The fail-closed cases matter most: a short or failed read
# must print no verdict, because "merged=0" from an unread page looks exactly like "never delivered".

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/delivered-open-candidates.sh"
[ -f "$SCRIPT" ] || {
  echo "FAIL: script not found at $SCRIPT" >&2
  exit 1
}
command -v jq >/dev/null 2>&1 || {
  echo "FAIL: jq is required" >&2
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
    echo "delivered-open-candidates.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
pass=0
fail=0

# The stub answers a GraphQL read from gql-<n>[-<cursor>].json, a mention search from
# mention-<n>.json and the organisation search from org.json. A missing fixture is a failed call.
cat >"$FIX/gh" <<'EOF'
#!/usr/bin/env bash
fix=$(dirname "$0")
printf '%s\n' "$*" >>"$fix/calls"
if [ "${2:-}" = rate_limit ]; then
  [ ! -f "$fix/rate-fail" ] || exit 1
  cat "$fix/rate.json"; exit
fi
n=""; after=""; q=""
for a in "$@"; do
  case "$a" in
    number=*) n=${a#number=} ;;
    after=*) after=-${a#after=} ;;
    q=*) q=${a#q=} ;;
  esac
done
if [ -n "$n" ]; then file="$fix/gql-$n$after.json"
elif [[ "$q" == *"in:body"* ]]; then n=$(awk '{print $3}' <<<"$q"); file="$fix/mention-$n.json"
elif [[ "$q" != *archived:false* ]] && [ -f "$fix/org-control.json" ]; then file="$fix/org-control.json"
else file="$fix/org.json"
fi
[ ! -f "$file.fail" ] || { cat "$file.fail" >&2; exit 1; }
[ -f "$file" ] || exit 1
cat "$file"
EOF
chmod +x "$FIX/gh"
jq -n '{resources:{search:{limit:30,remaining:30,reset:2000000000}}}' >"$FIX/rate.json"

# pr <kind> <number> <state> [closing] — one timeline node
pr() {
  case "$1" in
  xref) jq -nc --argjson n "$2" --arg s "$3" --argjson c "${4:-false}" \
    '{__typename: "CrossReferencedEvent", willCloseTarget: $c, source: {__typename: "PullRequest", number: $n, state: $s, repository: {nameWithOwner: "o/r"}}}' ;;
  link) jq -nc --argjson n "$2" --arg s "$3" \
    '{__typename: "ConnectedEvent", subject: {__typename: "PullRequest", number: $n, state: $s, repository: {nameWithOwner: "o/r"}}}' ;;
  issue) jq -nc '{__typename: "CrossReferencedEvent", willCloseTarget: false, source: {__typename: "Issue"}}' ;;
  commit) jq -nc '{__typename: "ReferencedEvent", commit: {associatedPullRequests: {totalCount: 0, nodes: []}}}' ;;
  esac
}

# gql <issue> <total> <next-cursor|""> <file-suffix> <node>... — one GraphQL page
gql() {
  local n=$1 total=$2 next=$3 suffix=$4
  shift 4
  printf '%s\n' "$@" | jq -s --argjson total "$total" --arg next "$next" '{data: {repository: {issue: {
      state: "OPEN", subIssuesSummary: {total: 2, completed: 1},
      timelineItems: {totalCount: $total, pageInfo: {hasNextPage: ($next != ""), endCursor: (if $next == "" then null else $next end)}, nodes: .}}}}}' \
    >"$FIX/gql-$n$suffix.json"
}

# mention <issue> [<number>:<state>:<body>]... — a mention-search result; state is merged|open|closed
mention() {
  local n=$1
  shift
  printf '%s\n' "$@" | jq -R 'select(length > 0) | split(":") as $p | {
      repository_url: "https://api.github.com/repos/o/r", number: ($p[0] | tonumber),
      state: (if $p[1] == "open" then "open" else "closed" end),
      pull_request: {merged_at: (if $p[1] == "merged" then "2026-01-01T00:00:00Z" else null end)},
      body: ($p[2:] | join(":"))}' | jq -s '{total_count: length, incomplete_results: false, items: .}' >"$FIX/mention-$n.json"
}

# Invoke the actual checker with the fixture forge and retain its diagnostics for assertions.
run() { DELIVERED_OPEN_GH="$FIX/gh" "${TEST_BASH:-bash}" "$SCRIPT" "$@" 2>&1; }

# check <name> <want-rc> <want-substring|""> <reject-substring|""> args...
check() {
  local name=$1 want_rc=$2 want=$3 reject=$4
  shift 4
  local out rc=0
  out=$(run "$@") || rc=$?
  if [ "$rc" -ne "$want_rc" ]; then
    echo "FAIL: $name — exit $rc, want $want_rc: $out"
    fail=$((fail + 1))
    return
  fi
  if [ -n "$want" ] && ! grep -qF -- "$want" <<<"$out"; then
    echo "FAIL: $name — missing '$want': $out"
    fail=$((fail + 1))
    return
  fi
  if [ -n "$reject" ] && grep -qF -- "$reject" <<<"$out"; then
    echo "FAIL: $name — must not print '$reject': $out"
    fail=$((fail + 1))
    return
  fi
  echo "ok: $name"
  pass=$((pass + 1))
}

# 1 — one merged PR, the platform#2972 shape
gql 1 2 "" "" "$(pr xref 10 MERGED)" "$(pr issue)"
mention 1
check "a single merged PR is a single candidate" 1 \
  "CANDIDATE-SINGLE o/r#1 state=OPEN merged=1 open=0 closing=0 subissues=1/2" "" --issue o/r#1

# 2 — an umbrella: several merged PRs, each counted once
gql 2 4 "" "" "$(pr xref 20 MERGED)" "$(pr xref 21 MERGED)" "$(pr xref 22 MERGED)" "$(pr xref 22 MERGED)"
mention 2
check "several merged PRs are a multi candidate, deduplicated" 1 "CANDIDATE-MULTI o/r#2 state=OPEN merged=3 " "" --issue o/r#2

# 3 — an open PR means work is in flight
gql 3 2 "" "" "$(pr xref 30 MERGED)" "$(pr xref 31 OPEN)"
mention 3
check "an open PR is never a candidate" 0 "NOT-CANDIDATE o/r#3 state=OPEN merged=1 open=1" "" --issue o/r#3

# 4 — no reference at all
gql 4 1 "" "" "$(pr commit)"
mention 4
check "a commit-only reference with no PR is not a candidate" 0 "NOT-CANDIDATE o/r#4 state=OPEN merged=0 open=0" "" --issue o/r#4

# 5 — a closing reference and a manual link on the same PR count as one closing PR
gql 5 2 "" "" "$(pr xref 50 MERGED true)" "$(pr link 50 MERGED)"
mention 5
check "a PR referenced twice counts once, closing when any reference closes" 1 "merged=1 open=0 closing=1" "" --issue o/r#5

# 6 — a body mention with no timeline event (platform#2973 -> #2972); foreign and longer numbers ignored
gql 6 0 "" ""
mention 6 "60:merged:Delivers #6 end to end." "61:merged:See other/repo#6 for context." "62:merged:Tracks #66 and #600." "63:closed:Abandoned attempt at #6."
check "a body-only mention counts; owner/repo#n and longer numbers do not" 1 \
  "CANDIDATE-SINGLE o/r#6 state=OPEN merged=1 open=0" "" --issue o/r#6

# Foreign release-note links name their own repository's issue, never a local issue
# with the same number (monorepo#4237). These exercise the actual body-search path.
gql 4114 0 "" ""
mention 4114 '2807:merged:<a href="https://redirect.github.com/withastro/starlight/pull/4114">#4114</a>'
check "the real HTML release-note shape is not local delivery" 0 \
  "NOT-CANDIDATE o/r#4114 state=OPEN merged=0 open=0" "" --issue o/r#4114

gql 202 0 "" ""
mention 202 '2020:merged:See [#202](https://github.com/other/repo/issues/202).'
check "a foreign Markdown label is not a bare local reference" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#202

gql 203 0 "" ""
mention 203 '2030:merged:<a href="https://github.com/other/repo/issues/203"><code>#203</code></a>'
check "nested HTML in a foreign link stays foreign" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#203

gql 204 0 "" ""
mention 204 '2040:merged:Delivers https://github.com/o/r/issues/204.'
check "an explicit local issue URL counts without a numeric label" 1 "merged=1 open=0" "" --issue o/r#204

gql 205 0 "" ""
mention 205 '2050:merged:<a href="https://github.com/o/r/issues/205">#205</a>'
check "a link to the local issue still counts" 1 "merged=1 open=0" "" --issue o/r#205

gql 206 0 "" ""
mention 206 '2060:merged:[#206](https://github.com/O/R/issues/206)'
check "a local Markdown link is matched case insensitively" 1 "merged=1 open=0" "" --issue o/r#206

gql 207 0 "" ""
mention 207 '2070:merged:Upstream [#207](https://github.com/other/repo/issues/207); fixes #207 here.'
check "foreign links cannot hide a separate genuine bare reference" 1 "merged=1 open=0" "" --issue o/r#207

gql 208 0 "" ""
mention 208 '2080:merged:See https://github.com/o/r/issues/2080 and other/repo#208.'
check "a longer local URL and foreign qualified reference stay excluded" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#208

gql 209 0 "" ""
mention 209 '2090:merged:placeholder'
jq '.items[0].body = "See [#209][upstream].\n\n[upstream]: https://github.com/other/repo/issues/209"' \
  "$FIX/mention-209.json" >"$FIX/mention-209-new.json"
mv "$FIX/mention-209-new.json" "$FIX/mention-209.json"
check "a foreign reference-style link label stays excluded" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#209

gql 210 0 "" ""
mention 210 '2100:merged:Not an issue: https://github.com/o/r/issues/210legacy'
check "a local URL must end its issue number at a route boundary" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#210

gql 211 0 "" ""
mention 211 '2110:merged:See https://github.com/other/repo/issues/211?text=#211'
check "a foreign URL fragment is not a bare local reference" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#211

gql 212 0 "" ""
mention 212 '2120:merged:https://github.com/o/r/issues/212#issuecomment-123'
check "a local comment fragment retains its issue reference" 1 "merged=1 open=0" "" --issue o/r#212

gql 213 0 "" ""
mention 213 '2130:merged:https://other.example/path/https://github.com/o/r/issues/213'
check "a local-looking substring inside a foreign URL stays foreign" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#213

gql 214 0 "" ""
mention 214 '2140:merged:https://other.example/?next=https://github.com/o/r/issues/214'
check "a redirect query cannot impersonate a local issue URL" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#214

gql 215 0 "" ""
mention 215 '2150:merged:https://github.com/o/r/issues/215.md'
check "a filename suffix is not an issue route" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#215

gql 216 0 "" ""
mention 216 '2160:merged:Delivered [#216] without a link.'
check "plain bracketed references retain their meaning" 1 "merged=1 open=0" "" --issue o/r#216

gql 217 0 "" ""
mention 217 '2170:merged:https://github.com/o/r/issues/217!'
check "sentence punctuation does not hide a canonical issue URL" 1 "merged=1 open=0" "" --issue o/r#217

gql 218 0 "" ""
mention 218 '2180:merged:www.example.com/?next=#218'
check "a schemeless foreign URL is not a local reference" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#218

gql 219 0 "" ""
mention 219 '2190:merged:a+#219@example.com'
check "a GFM email is not a local reference" 0 "merged=0 open=0" "CANDIDATE-SINGLE" --issue o/r#219

# 7 — two pages accumulate
gql 7 2 "c2" "" "$(pr xref 70 MERGED)"
gql 7 2 "" "-c2" "$(pr xref 71 MERGED)"
mention 7
check "references on a second page are read" 1 "CANDIDATE-MULTI o/r#7 state=OPEN merged=2" "" --issue o/r#7

# 8 — a short read prints no verdict
gql 8 3 "" "" "$(pr xref 80 MERGED)"
mention 8
check "a read shorter than totalCount is UNKNOWN and prints no verdict" 2 "read 1 of 3 references" "o/r#8 state=" --issue o/r#8

# 9 — a failed read prints no verdict, and stops before later issues
check "a failed reference read is UNKNOWN" 2 "o/r#9: reference read failed" "CANDIDATE" --issue o/r#9 --issue o/r#1

# 10 — an incomplete mention search is UNKNOWN
gql 10 1 "" "" "$(pr xref 100 MERGED)"
jq -n '{total_count: 1, incomplete_results: true, items: []}' >"$FIX/mention-10.json"
check "an incomplete mention search is UNKNOWN" 2 "mention search reported incomplete results" "o/r#10 state=" --issue o/r#10

# 11 — a GraphQL payload carrying errors is UNKNOWN
jq '. + {errors: [{message: "boom"}]}' "$FIX/gql-1.json" >"$FIX/gql-11.json"
mention 11
check "a GraphQL error is UNKNOWN" 2 "the read returned errors" "o/r#11 state=" --issue o/r#11

# 14 — a commit whose PR list is longer than the page read is UNKNOWN
gql 14 1 "" "" "$(jq -nc '{__typename: "ReferencedEvent", commit: {associatedPullRequests: {totalCount: 6, nodes: [range(5) | {number: (140 + .), state: "MERGED", repository: {nameWithOwner: "o/r"}}]}}}')"
mention 14
check "a truncated commit-to-PR list is UNKNOWN" 2 "belongs to more PRs than were read" "o/r#14 state=" --issue o/r#14

# 15 — a mention search that counted more items than it returned is UNKNOWN
gql 15 1 "" "" "$(pr xref 150 MERGED)"
jq -n '{total_count: 1, incomplete_results: false, items: []}' >"$FIX/mention-15.json"
check "a short mention search is UNKNOWN" 2 "fewer items than it counted" "o/r#15 state=" --issue o/r#15

# 12 — portfolio mode reads the organisation search, and a short search is UNKNOWN
jq -n '{total_count: 2, incomplete_results: false, items: [
  {repository_url: "https://api.github.com/repos/o/r", number: 1},
  {repository_url: "https://api.github.com/repos/o/r", number: 3}]}' >"$FIX/org.json"
check "--oldest reads each listed issue" 1 "NOT-CANDIDATE o/r#3" "" --oldest 2 --type Security
jq -n '{total_count: 5, incomplete_results: false, items: [{repository_url: "https://api.github.com/repos/o/r", number: 1}]}' >"$FIX/org.json"
check "--oldest with fewer issues than promised is UNKNOWN" 2 "returned 1 of 2 issues" "CANDIDATE" --oldest 2

# 13 — usage errors
check "no arguments is UNKNOWN" 2 "usage" ""
check "a malformed --issue is UNKNOWN" 2 "must be <owner/repo>#<n>" "" --issue o/r-1
check "--type without --oldest is UNKNOWN" 2 "--type needs --oldest" "" --issue o/r#1 --type Bug
check "--oldest above the page size is UNKNOWN" 2 "--oldest must be 1..100" "" --oldest 101

# A complete requested list must make bounded progress, with an exact continuation.
for ((n = 1001; n <= 1100; n++)); do
  gql "$n" 0 "" ""
  mention "$n"
done
jq -n '{total_count:100,incomplete_results:false,items:[range(1001;1101)|
  {repository_url:"https://api.github.com/repos/o/r",number:.}]}' >"$FIX/org.json"
: >"$FIX/calls"
check "100 issues yield a bounded resumable batch" 2 \
  "completed=6 remaining=94" "o/r#1007 state=" --oldest 100
if [ "$(grep -c 'search/issues' "$FIX/calls")" = 7 ] &&
  [ "$(grep -c 'api rate_limit' "$FIX/calls")" = 1 ]; then
  echo "ok: a batch spends at most one quarter of the search limit"
  pass=$((pass + 1))
else
  echo "FAIL: unbounded search requests"
  fail=$((fail + 1))
fi
check "continuation uses explicit unchecked issues" 0 "o/r#1008 state=" "o/r#1006 state=" \
  --issue o/r#1007 --issue o/r#1008
# Exercise the actual printed command, with only this test's synthetic repository names.
first=$(run --oldest 100) || [ "$?" = 2 ]
resume=$(sed -n 's/^resume: //p' <<<"$first")
continued_rc=0
continued=$(DELIVERED_OPEN_GH="$FIX/gh" "${TEST_BASH:-bash}" -c "$resume" 2>&1) || continued_rc=$?
if [ "$continued_rc" = 2 ] && grep -qF 'o/r#1007 state=' <<<"$continued" &&
  grep -qF 'completed=7 remaining=87' <<<"$continued" &&
  ! grep -qF 'o/r#1006 state=' <<<"$continued"; then
  echo "ok: the printed continuation advances without repeating completed issues"
  pass=$((pass + 1))
else
  echo "FAIL: printed continuation did not advance: $continued"
  fail=$((fail + 1))
fi

jq -n '{resources:{search:{limit:30,remaining:4,reset:2000000000}}}' >"$FIX/rate.json"
: >"$FIX/calls"
check "low allowance preserves checked progress" 2 "completed=1 remaining=1" "o/r#1002 state=" \
  --issue o/r#1001 --issue o/r#1002
if [ "$(grep -c 'search/issues' "$FIX/calls")" = 1 ]; then
  echo "ok: low allowance leaves three quarters available"
  pass=$((pass + 1))
else
  echo "FAIL: low allowance was overspent"
  fail=$((fail + 1))
fi
jq -n '{resources:{search:{limit:30,remaining:0,reset:2000000000}}}' >"$FIX/rate.json"
: >"$FIX/calls"
check "empty allowance defers the original selection" 2 "--oldest 100" "state=" --oldest 100
if ! grep -q 'search/issues' "$FIX/calls"; then
  echo "ok: empty allowance makes no search request"
  pass=$((pass + 1))
else
  echo "FAIL: empty allowance still searched"
  fail=$((fail + 1))
fi

jq -n '{resources:{search:{limit:30,remaining:30,reset:2000000000}}}' >"$FIX/rate.json"
printf '%s\n' 'gh: API rate limit exceeded (HTTP 403)' >"$FIX/mention-1002.json.fail"
check "a concurrent rate refusal defers only unfinished work" 2 "completed=1 remaining=1" "o/r#1002 state=" \
  --issue o/r#1001 --issue o/r#1002
check "rate refusal uses the incomplete-read exit with a deferred diagnostic" 2 "DEFERRED" "UNKNOWN" \
  --issue o/r#1001 --issue o/r#1002
printf '%s\n' 'gh: HTTP 503 service unavailable' >"$FIX/mention-1002.json.fail"
check "a failed read remains UNKNOWN and retains progress" 2 "completed=1 remaining=1" "o/r#1002 state=" \
  --issue o/r#1001 --issue o/r#1002
check "ordinary read failure is distinct from rate deferral" 2 "UNKNOWN" "DEFERRED" \
  --issue o/r#1001 --issue o/r#1002
rm "$FIX/mention-1002.json.fail"
touch "$FIX/rate-fail"
check "an unreadable allowance is UNKNOWN before any verdict" 2 "search allowance read failed" "state=" --issue o/r#1
rm "$FIX/rate-fail"
jq -n '{resources:{search:{limit:30,remaining:31,reset:2000000000}}}' >"$FIX/rate.json"
check "an inconsistent allowance is UNKNOWN" 2 "invalid search allowance" "state=" --issue o/r#1
jq -n '{resources:{search:{limit:30,remaining:30,reset:2000000000}}}' >"$FIX/rate.json"
cat "$FIX/rate.json" >>"$FIX/rate-copy.json"
cat "$FIX/rate-copy.json" >>"$FIX/rate.json"
check "multiple allowance payloads are UNKNOWN" 2 "invalid search allowance" "state=" --issue o/r#1

# False filtered zeros must not become a completed empty selection, and the control
# spends the same bounded search allowance as discovery and mention lookups.
jq -n '{resources:{search:{limit:30,remaining:30,reset:2000000000}}}' >"$FIX/rate.json"
jq -n '{total_count:0,incomplete_results:false,items:[]}' >"$FIX/org.json"
jq -n '{total_count:1,incomplete_results:false,items:[{number:9}]}' >"$FIX/org-control.json"
: >"$FIX/calls"
check 'a contradicted filtered zero is UNKNOWN' 2 'empty archived-filter discovery not confirmed' 'CANDIDATE' --oldest 1 --type Security
if [ "$(grep -c 'type:Security' "$FIX/calls")" -eq 2 ]; then
  echo 'ok: the zero control preserves the selected issue type'
  pass=$((pass + 1))
else
  echo 'FAIL: the zero control lost the issue type'
  fail=$((fail + 1))
fi
jq -n '{total_count:0,items:[]}' >"$FIX/org-control.json"
check 'an incomplete control shape is UNKNOWN' 2 'empty archived-filter discovery not confirmed' 'CANDIDATE' --oldest 1
jq -n '{total_count:0,incomplete_results:false,items:[]}' >"$FIX/org-control.json"
check 'two complete zero reads form a valid empty selection' 0 '' 'CANDIDATE' --oldest 1
printf 'gh: HTTP 503\n' >"$FIX/org-control.json.fail"
check 'a failed zero control is UNKNOWN' 2 'search read failed' 'CANDIDATE' --oldest 1
rm "$FIX/org-control.json.fail"
jq -n '{resources:{search:{limit:30,remaining:4,reset:2000000000}}}' >"$FIX/rate.json"
check 'the zero control cannot overspend the invocation budget' 2 'DEFERRED' 'CANDIDATE' --oldest 1

echo "delivered-open-candidates: $pass passed, $fail failed"
test_run_completed=1
[ "$fail" -eq 0 ]
