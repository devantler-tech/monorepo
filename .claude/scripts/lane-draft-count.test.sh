#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/guides/durable-memory.md .claude/scripts/contract-text.sh
# test-inputs: .claude/scripts/forge-read.sh .claude/scripts/hypothesis-id-reserve.sh
# test-inputs: .claude/scripts/go-helper-build.sh
# test-inputs: .claude/scripts/hypothesis-id-reserve.test.sh
# test-inputs: .claude/scripts/submodule-pin-currency.sh
# test-inputs: .claude/scripts/submodule-pin-currency.test.sh
# test-inputs: .claude/skills/portfolio-maintenance/SKILL.md .github/workflows/ci.yaml AGENTS.md
# lane-draft-count.test.sh — RED/GREEN coverage for lane-draft-count.sh (monorepo#2562).
#
# The cases that matter most are the fail-closed ones: an unproven read must never print a number,
# because a count below the cap reads exactly like permission to open another draft.
#
# Fixtures are synthetic and hermetic. Live cases stub the forge reader and any gh calls.

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/lane-draft-count.sh"
if [ ! -f "$SCRIPT" ]; then
  printf 'FAIL: script not found at %s\n' "$SCRIPT" >&2
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "FAIL: jq is required" >&2
  exit 1
fi

FIX=$(mktemp -d)
test_run_completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$FIX"
  if [ "${test_run_completed}" != 1 ]; then
    echo "lane-draft-count.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
pass=0
fail=0

cat >"$FIX/registry.json" <<'EOF'
{"version":1,"instances":{"claude-local":{"namespace":"claude","authors":{"rest":"devantler"}},"codex-local":{"namespace":"codex","authors":{"rest":"devantler"}}}}
EOF

# drafts <file> <headRefName[:x|:a]>... — writes a fixture array; ":x" marks a fork branch and
# ":a" an author other than the registered identity
drafts() {
  local out=$1
  shift
  printf '%s\n' "$@" | jq -R 'split(":") | {headRefName: .[0], isCrossRepository: (.[1] == "x"),
      author: {login: (if .[1] == "a" then "someone-else" else "devantler" end)}}' |
    jq -s 'to_entries | map(.value + {id: ("PR_" + (.key | tostring))})' >"$out"
}

# run <fixture> [args...] — every seam defaults to a complete, stable read; a case overrides one
# seam at a time via the environment.
run() {
  local fixture=$1
  shift
  LANE_DRAFTS_JSON="$fixture" \
    LANE_DRAFTS_JSON_2="${T_SECOND:-$fixture}" \
    LANE_REPOS_EXPECTED="${T_EXPECTED:-26}" \
    LANE_REPOS_VISIBLE="${T_VISIBLE:-26}" \
    LANE_REPOS_VISIBLE_2="${T_VISIBLE_2:-${T_VISIBLE:-26}}" \
    LANE_REPOS_VISIBLE_3="${T_VISIBLE_3:-${T_VISIBLE_2:-${T_VISIBLE:-26}}}" \
    bash "$SCRIPT" --instances "${T_REGISTRY:-$FIX/registry.json}" "$@" 2>/dev/null
}

# check <name> <want-rc> <want-stdout-substring> <fixture> [args...]
check() {
  local name=$1 want_rc=$2 want=$3 fixture=$4
  shift 4
  local out rc=0
  out=$(run "$fixture" "$@") || rc=$?
  # Here-strings, not `printf | grep -q`: under pipefail a match that closes the pipe early makes
  # printf's SIGPIPE (141) the pipeline status, which fails a passing check and passes a failing one.
  if [ "$rc" -eq "$want_rc" ] && grep -qF -- "$want" <<<"$out"; then
    if [ "$want_rc" -eq 2 ] && grep -q "drafts=" <<<"$out"; then
      fail=$((fail + 1))
      echo "FAIL: $name (UNKNOWN leaked a count)"
      return
    fi
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $name (rc=$rc want=$want_rc)"
    printf '%s\n' "$out" | sed 's/^/    /'
  fi
}

drafts "$FIX/three.json" claude/a-1 claude/b-2 claude/c-3 codex/d-4 renovate/e
check "within cap exits 0 with the lane count" 0 "lane=claude drafts=3 cap=20 verdict=WITHIN" "$FIX/three.json" --lane claude
check "every registered lane and the remainder are counted" 0 "open_drafts: claude=3 codex=1 other=1 total=5" "$FIX/three.json" --lane codex
check "exactly at the cap is still WITHIN" 0 "verdict=WITHIN" "$FIX/three.json" --lane claude --cap 3
check "one over the cap is OVER and exits 1" 1 "lane=claude drafts=3 cap=2 verdict=OVER" "$FIX/three.json" --lane claude --cap 2
echo '[]' >"$FIX/none.json"
check "no open drafts at all is WITHIN with zero" 0 "lane=claude drafts=0 cap=20 verdict=WITHIN" "$FIX/none.json" --lane claude

# Coverage: a repository the credential cannot list contributes nothing.
T_VISIBLE=24 check "a credential blind to some repositories is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude
T_EXPECTED=x check "an unreadable private-repository total is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude
T_VISIBLE_2=27 check "a repository appearing between the two passes is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude
T_VISIBLE_3=27 check "a repository appearing after the last scan is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude

# The default cap and the contract's number are two copies of one decision: if the row is
# remeasured and this default is not, the script keeps allowing drafts against the old limit.
contract_cap=$(grep -oE 'more than \*{0,2}[0-9]+\*{0,2} open drafts' "$SCRIPT_DIR/../../AGENTS.md" | grep -oE '[0-9]+' | head -1 || true)
script_cap=$(grep -oE '^CAP=[0-9]+' "$SCRIPT" | grep -oE '[0-9]+' || true)
if [ -n "$contract_cap" ] && [ "$contract_cap" = "$script_cap" ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: default cap $script_cap does not match the AGENTS.md row ($contract_cap)"
fi
# …and the default must actually be the value the boundary uses, not just a variable that matches.
out=$(run "$FIX/three.json" --lane claude --cap "$script_cap")
at_cap=$(printf '%s' "$out" | grep -oE 'cap=[0-9]+')
if [ "$at_cap" = "cap=$script_cap" ] && grep -qF -- "$at_cap" <<<"$(run "$FIX/three.json" --lane claude)"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: the default cap is not the one the verdict uses ($at_cap)"
fi

# Stability: the two full reads must agree on every draft's attribution.
jq '.[4].id = "PR_new"' "$FIX/three.json" >"$FIX/churn.json"
T_SECOND="$FIX/churn.json" check "one draft closing while another opens is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude
jq '.[4].headRefName = "claude/renamed-5"' "$FIX/three.json" >"$FIX/renamed.json"
T_SECOND="$FIX/renamed.json" check "a branch renamed between reads is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude
jq '.[4].id = .[0].id' "$FIX/three.json" >"$FIX/dup.json"
check "a draft appearing twice in one read is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/dup.json" --lane claude

# Attribution: same-repository branch in the lane's namespace, by the lane's registered author.
drafts "$FIX/lookalike.json" claude/a-1 claudex/b-2 claude-x/c-3 claude/fork-4:x
check "lookalike prefixes and fork branches are not the lane" 0 "open_drafts: claude=1 codex=0 other=3 total=4" "$FIX/lookalike.json" --lane claude
drafts "$FIX/impostor.json" claude/a-1 claude/b-2:a claude/c-3:a
check "a lane-prefixed branch by another author is not the lane" 0 "open_drafts: claude=1 codex=0 other=2 total=3" "$FIX/impostor.json" --lane claude

# Usage and registry errors are UNKNOWN, never a verdict.
check "an unregistered lane is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane cursor
check "a missing lane is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json"
check "a non-numeric cap is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude --cap many
echo '{"version":1,"instances":{}}' >"$FIX/empty.json"
T_REGISTRY="$FIX/empty.json" check "an empty registry is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude
echo '{"version":1,"instances":{"claude-local":{"namespace":"claude"}}}' >"$FIX/noauthor.json"
# An instance may register further authors: every one of them counts for its own lane, and only there.
jq 'def author($n): {cli: "app/\($n)", rest: "\($n)[bot]", graphql: $n, search: "app/\($n)"};
  .instances["codex-local"].furtherAuthors = [author("second"), author("third")]' "$FIX/registry.json" >"$FIX/further.json"
jq '.[0].author.login = "second[bot]" | .[3].author.login = "third[bot]"' "$FIX/three.json" >"$FIX/further-drafts.json"
T_REGISTRY="$FIX/further.json" check "a further author counts for its own lane only" 0 "open_drafts: claude=2 codex=1 other=2 total=5" "$FIX/further-drafts.json" --lane codex
check "an unregistered further author counts for no lane" 0 "open_drafts: claude=2 codex=0 other=3 total=5" "$FIX/further-drafts.json" --lane codex
for further in '[{"cli":"app/second"}]' '[{"rest":"second[bot]"}]' '[{"cli":"a","rest":"","graphql":"c","search":"d"}]' \
  '[{"cli":"a","rest":7,"graphql":"c","search":"d"}]' '["second[bot]"]' '"second[bot]"' false true 0 '{}' \
  '{"alias":{"cli":"a","rest":"second[bot]","graphql":"c","search":"d"}}'; do
  jq --argjson f "$further" '.instances["codex-local"].furtherAuthors = $f' "$FIX/registry.json" >"$FIX/further-bad.json"
  T_REGISTRY="$FIX/further-bad.json" check "malformed further authors $further are UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude
done
for further in '[]' null; do
  jq --argjson f "$further" '.instances["codex-local"].furtherAuthors = $f' "$FIX/registry.json" >"$FIX/further-none.json"
  T_REGISTRY="$FIX/further-none.json" check "further authors $further are none" 0 "lane=claude drafts=3 cap=20 verdict=WITHIN" "$FIX/three.json" --lane claude
done
T_REGISTRY="$FIX/noauthor.json" check "a registry lane without an author is UNKNOWN" 2 "verdict=UNKNOWN" "$FIX/three.json" --lane claude

# The live path reads through the conditional reader. A stub stands in for it here, so these cases
# cover what the script does with the reader's answer: one line of pages per endpoint, in order.
[ -x "$SCRIPT_DIR/forge-read.sh" ] ||
  {
    echo "FAIL: the default conditional reader is missing or not executable" >&2
    fail=$((fail + 1))
  }
cat >"$FIX/reader" <<'STUB'
#!/usr/bin/env bash
# reader stub: answers `read <endpoint>...` from STUB_* and counts its calls in STUB_CALLS.
set -euo pipefail
[ "$1" = read ] || exit 2; shift
calls=$(($(cat "$STUB_CALLS" 2>/dev/null || echo 0) + 1)); echo "$calls" > "$STUB_CALLS"
[ "${STUB_FAIL_AT:-0}" != "$calls" ] || exit 2
for endpoint in "$@"; do
  case "$endpoint" in
    orgs/devantler-tech)
      private=${STUB_PRIVATE:-1}
      [ "${STUB_NEW_REPO_AT:-99}" -gt "$calls" ] || private=2
      printf '[{"public_repos":%s,"total_private_repos":%s}]\n' "$((2 + ${STUB_EXTRA_REPOS:-0}))" "$private" ;;
    orgs/devantler-tech/repos\?type=all\&per_page=100)
      if [ "${STUB_ALL_ARCHIVED:-0}" = 1 ]; then
        echo '[[{"name":"one","archived":true},{"name":"two","archived":true},{"name":"old","archived":true}]]'
      elif [ "${STUB_NEW_REPO_AT:-99}" -le "$calls" ] || { [ "${STUB_REPO_FLAPS:-0}" = 1 ] && [ $((calls % 4)) = 1 ]; }; then
        echo '[[{"name":"one","archived":false},{"name":"two","archived":false}],[{"name":"old","archived":true},{"name":"new","archived":false}]]'
      elif [ "${STUB_EXTRA_REPOS:-0}" -gt 0 ]; then
        printf '[[{"name":"one","archived":false},{"name":"two","archived":false},{"name":"old","archived":true}'
        for ((i = 1; i <= STUB_EXTRA_REPOS; i++)); do
          printf ',{"name":"extra-%s","archived":false}' "$i"
        done
        printf ']]\n'
      else
        echo '[[{"name":"one","archived":false},{"name":"two","archived":false}],[{"name":"old","archived":true}]]'
      fi ;;
    repos/devantler-tech/one/pulls\?state=open\&per_page=100)
      if [ "$calls" -lt "${STUB_SETTLED_AT:-0}" ]; then
        # Another draft on every read until then, as while agents open and close them.
        printf '[[{"node_id":"X%s","draft":true,"head":{"ref":"claude/x","repo":{"full_name":"devantler-tech/one"}},"base":{"repo":{"full_name":"devantler-tech/one"}},"user":{"login":"devantler"}}]]\n' "$calls"
      else echo "${STUB_ONE:-$STUB_ONE_DEFAULT}"; fi ;;
    repos/devantler-tech/two/pulls\?state=open\&per_page=100) [ "${STUB_SHORT:-0}" = 1 ] || echo '[[]]' ;;
    repos/devantler-tech/new/pulls\?state=open\&per_page=100 | repos/devantler-tech/extra-*/pulls\?state=open\&per_page=100) echo '[[]]' ;;
    *) exit 2 ;;
  esac
done
# A reader that fails after it has printed a whole answer.
[ "${STUB_LATE_FAIL_AT:-0}" != "$calls" ] || exit 2
STUB
chmod +x "$FIX/reader"
pull() { printf '{"node_id":"%s","draft":%s,"head":{"ref":"%s","repo":{"full_name":"%s"}},"base":{"repo":{"full_name":"devantler-tech/one"}},"user":{"login":"%s"}}' "$@"; }
STUB_ONE_DEFAULT="[[$(pull A true claude/a-1 devantler-tech/one devantler),$(pull B false claude/b-2 devantler-tech/one devantler)],[$(pull C true codex/c-3 devantler-tech/one devantler),$(pull D true claude/d-4 fork/one devantler),$(pull E true claude/e-5 devantler-tech/one someone-else)]]"
export STUB_ONE_DEFAULT

# live <name> <want-rc> <want-stdout-substring> — uses the reader stub unless T_LIVE_READER is empty
live() {
  local name=$1 want_rc=$2 want=$3 out rc=0
  rm -f "$FIX/calls"
  out=$(STUB_CALLS="$FIX/calls" LANE_FORGE_READ="${T_LIVE_READER-$FIX/reader}" \
    bash "$SCRIPT" --instances "${T_LIVE_REGISTRY:-$FIX/registry.json}" --lane claude 2>/dev/null) || rc=$?
  if [ "$rc" -eq "$want_rc" ] && grep -qF -- "$want" <<<"$out" && ! { [ "$want_rc" -eq 2 ] && grep -q "drafts=" <<<"$out"; }; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $name (rc=$rc want=$want_rc)"
    printf '%s\n' "$out" | sed 's/^/    /'
  fi
}

live "the live path counts drafts on every page, by lane, fork and author" 0 "open_drafts: claude=1 codex=1 other=2 total=4"
if [ "$(cat "$FIX/calls")" = 5 ]; then pass=$((pass + 1)); else
  fail=$((fail + 1))
  echo "FAIL: a count must take three inventories and two draft reads, took $(cat "$FIX/calls")"
fi
for at in 1 2 3 4 5; do
  STUB_FAIL_AT=$at live "a failed read (call $at) is UNKNOWN" 2 "verdict=UNKNOWN"
done
for at in 1 2 3 4 5; do
  STUB_LATE_FAIL_AT=$at live "a reader failing after a whole answer (call $at) is UNKNOWN" 2 "verdict=UNKNOWN"
done
STUB_ALL_ARCHIVED=1 live "an organisation with only archived repositories counts none" 0 "open_drafts: claude=0 codex=0 other=0 total=0"
if [ "$(cat "$FIX/calls")" = 3 ]; then pass=$((pass + 1)); else
  fail=$((fail + 1))
  echo "FAIL: with nothing to read, only the three inventories are read"
fi
STUB_SHORT=1 live "a read answering for fewer repositories than asked is UNKNOWN" 2 "verdict=UNKNOWN"
STUB_ONE='[{"message":"Not Found"}]' live "a page that is not a list is UNKNOWN" 2 "verdict=UNKNOWN"
STUB_ONE='[]' live "an answer without a page is UNKNOWN" 2 "verdict=UNKNOWN"
STUB_PRIVATE=null live "an invisible private repository total is UNKNOWN" 2 "verdict=UNKNOWN"
STUB_PRIVATE=5 live "an inventory the credential cannot list in full is UNKNOWN" 2 "verdict=UNKNOWN"

# A change during the read asks for another read, never for a guess: only two reads in a row that
# agree give a count, and after five of them the answer stays UNKNOWN.
# settles <name> <want-calls> — a count that needed more reads, and exactly how many calls it took
settles() {
  live "$1" 0 "open_drafts: claude=1 codex=1 other=2 total=4"
  if [ "$(cat "$FIX/calls")" = "$2" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL: $1 took $(cat "$FIX/calls") calls, want $2"
  fi
}
STUB_SETTLED_AT=4 settles "a draft changing between the first two reads is counted from the next two" 7
STUB_SETTLED_AT=8 settles "drafts that settle for the last two reads are counted" 11
STUB_SETTLED_AT=99 live "drafts that never settle are UNKNOWN" 2 "verdict=UNKNOWN"
if [ "$(cat "$FIX/calls")" = 11 ]; then pass=$((pass + 1)); else
  fail=$((fail + 1))
  echo "FAIL: drafts that never settle must stop after five reads, took $(cat "$FIX/calls") calls"
fi
STUB_NEW_REPO_AT=3 settles "a repository appearing before the second read is included" 7
STUB_NEW_REPO_AT=5 settles "a repository appearing after the second read is included" 9
STUB_REPO_FLAPS=1 live "a repository listing that never settles is UNKNOWN" 2 "verdict=UNKNOWN"
STUB_SETTLED_AT=4 STUB_FAIL_AT=6 live "a failed further read is UNKNOWN" 2 "verdict=UNKNOWN"
STUB_SETTLED_AT=4 STUB_LATE_FAIL_AT=7 live "a further inventory failing after a whole answer is UNKNOWN" 2 "verdict=UNKNOWN"
STUB_ONE="[[$(pull A true claude/a-1 devantler-tech/one devantler),$(pull A true claude/a-1 devantler-tech/one devantler)]]" \
  live "a draft read twice in one pass is UNKNOWN" 2 "verdict=UNKNOWN"

# Count parser launches for two complete inventories of different sizes.
mkdir "$FIX/parser"
cat >"$FIX/parser/jq" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' jq >>"$LANE_PARSER_LOG"
exec "$LANE_REAL_JQ" "$@"
STUB
chmod +x "$FIX/parser/jq"
real_jq=$(command -v jq)
for extra in 0 30; do
  : >"$FIX/parser.log"
  STUB_EXTRA_REPOS=$extra LANE_REAL_JQ=$real_jq LANE_PARSER_LOG="$FIX/parser.log" PATH="$FIX/parser:$PATH" \
    live "complete portfolio with $extra extra repositories" 0 "open_drafts: claude=1 codex=1 other=2 total=4"
  launches=$(wc -l <"$FIX/parser.log")
  if [ "$launches" -le 19 ]; then
    pass=$((pass + 1))
    printf 'OK: %s extra repositories took %s jq launches\n' "$extra" "$launches"
  else
    fail=$((fail + 1))
    printf 'FAIL: %s extra repositories took %s jq launches, expected at most 19\n' "$extra" "$launches"
  fi
done

# Echo the requested aliases even for empty repositories. The GraphQL and REST
# spellings differ for the test lane so a reader cannot silently mix sources.
mkdir "$FIX/graphql"
jq '.instances["claude-local"].authors.graphql = "worker"
    | .instances["claude-local"].furtherAuthors = [
        {cli:"app/robot", rest:"robot[bot]", graphql:"robot", search:"app/robot"}]
    | .instances["codex-local"].authors.graphql = "devantler"' \
  "$FIX/registry.json" >"$FIX/graphql-registry.json"
cat >"$FIX/graphql/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$#" -eq 4 ] && [ "$1 $2 $3" = "api graphql -f" ] || exit 2
printf 'gh\n' >> "$STUB_GRAPHQL_CALLS"
calls=$(wc -l < "$STUB_GRAPHQL_CALLS")
jq -nc --arg query "${4#query=}" --arg mode "${STUB_GRAPHQL_MODE:-}" --argjson calls "$calls" '
  def pr($id; $branch; $author; $head; $draft):
    {id:$id, headRefName:$branch, isDraft:$draft, author:$author, headRepository:$head};
  {nameWithOwner:"devantler-tech/one"} as $same
  | {login:"worker",__typename:"User"} as $worker
  | [
      pr("A"; "claude/a-1"; $worker; $same; true),
      pr("B"; "claude/b-2"; $worker; $same; false),
      pr("C"; "codex/c-3"; {login:"devantler",__typename:"User"}; $same; true),
      pr("D"; "claude/d-4"; $worker; {nameWithOwner:"fork/one"}; true),
      pr("E"; "claude/e-5"; {login:"devantler",__typename:"User"}; $same; true),
      pr("F"; "claude/f-6"; null; $same; true),
      pr("G"; "claude/g-7"; $worker; null; true),
      pr("H"; "claude/h-8"; {login:"robot",__typename:"Bot"}; $same; true),
      pr("I"; "claude/i-9"; {login:"robot",__typename:"User"}; $same; true),
      pr("J"; "claude/j-10"; {login:"worker",__typename:"Bot"}; $same; true)
    ] as $one
  | {data: ([
      $query | scan("(r[0-9]+):repository\\(owner:\"devantler-tech\",name:\"([A-Za-z0-9._-]+)\"\\)")
      | .[0] as $alias | .[1] as $repo | (if $repo == "one" then $one else [] end) as $nodes
      | {key:$alias, value:{nameWithOwner:("devantler-tech/"+$repo),isArchived:false,
          pullRequests:{totalCount:($nodes|length),pageInfo:{hasNextPage:false},nodes:$nodes}}}
    ] | from_entries)}
  | if $mode == "missing" then del(.data.r1)
    elif $mode == "wrong" then .data.r0.nameWithOwner = "devantler-tech/wrong"
    elif $mode == "short" then .data.r0.pullRequests.totalCount += 1
    elif $mode == "unread" then del(.data.r0.pullRequests.nodes[0].author)
    elif $mode == "untyped" then del(.data.r0.pullRequests.nodes[0].author.__typename)
    elif $mode == "duplicate" then .data.r0.pullRequests.nodes[1].id = .data.r0.pullRequests.nodes[0].id
    elif $mode == "errors" then .errors = [{message:"partial response"}]
    elif $mode == "page" then .data.r0.pullRequests |= (.totalCount += 1 | .pageInfo.hasNextPage = true)
    elif $mode == "settle" and $calls == 1 then .data.r0.pullRequests.nodes[0].id = "prior"
    else . end'
[ "${STUB_GRAPHQL_MODE:-}" != "late-failure" ] || exit 2
STUB
chmod +x "$FIX/graphql/gh"

graph() {
  local expected_calls=$1
  shift
  : >"$FIX/graphql.calls"
  STUB_GRAPHQL_CALLS="$FIX/graphql.calls" PATH="$FIX/graphql:$PATH" \
    T_LIVE_REGISTRY="$FIX/graphql-registry.json" live "$@"
  if [ "$(wc -l <"$FIX/graphql.calls")" -eq "$expected_calls" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $1 took $(wc -l <"$FIX/graphql.calls") GraphQL reads, want $expected_calls"
  fi
}

for extra in 0 30; do
  STUB_EXTRA_REPOS=$extra graph 2 "two stable reads for $extra extra repositories" 0 \
    "open_drafts: claude=2 codex=1 other=6 total=9"
  [ "$(cat "$FIX/calls")" = 3 ] || {
    fail=$((fail + 1))
    echo "FAIL: wanted three inventory reads"
  }
done
STUB_EXTRA_REPOS=40 graph 4 "two batches per scan for 42 active repositories" 0 \
  "open_drafts: claude=2 codex=1 other=6 total=9"
for malformed in missing wrong short unread untyped duplicate errors late-failure; do
  STUB_GRAPHQL_MODE=$malformed graph 1 "GraphQL $malformed is UNKNOWN" 2 "verdict=UNKNOWN"
done

# The default reader must build once across the inventory before GraphQL pagination
# and all five reads in the REST restart (monorepo#5721).
mkdir "$FIX/reader-tmp"
cat >"$FIX/graphql/go" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$#" -eq 6 ] && [ "$1" = -C ] && [[ "$2" == */forge-read-go ]] &&
  [ "$3" = build ] && [ "$4" = -o ] && [ "$6" = . ] || exit 2
printf '%s\n' "$5" >>"$STUB_READER_BUILDS"
cp "$STUB_READER" "$5"
chmod +x "$5"
STUB
chmod +x "$FIX/graphql/go"
: >"$FIX/reader-builds"
T_LIVE_READER='' TMPDIR="$FIX/reader-tmp" STUB_READER="$FIX/reader" STUB_READER_BUILDS="$FIX/reader-builds" \
  STUB_GRAPHQL_MODE=page graph 1 "pagination restarts with a full REST count" 0 \
  "open_drafts: claude=1 codex=1 other=2 total=4"
[ "$(cat "$FIX/calls" 2>/dev/null)" = 6 ] || {
  fail=$((fail + 1))
  echo "FAIL: wanted all five REST reads after the first inventory"
}
builds=$(wc -l <"$FIX/reader-builds")
if [ "$builds" -ne 1 ]; then
  fail=$((fail + 1))
  printf 'FAIL: expected one reader build across GraphQL and REST, got %s\n' "$builds"
elif [ -e "$(cat "$FIX/reader-builds")" ]; then
  fail=$((fail + 1))
  echo "FAIL: the compiled reader was left behind"
else
  pass=$((pass + 1))
fi
STUB_GRAPHQL_MODE=settle graph 3 "GraphQL attribution must settle across two scans" 0 \
  "open_drafts: claude=2 codex=1 other=6 total=9"

# The run loop must consult this helper before opening a draft, and fail closed on it. The count is
# the orchestrator's to read: the survey subagent's read-only guard declares no route to this
# script, so a digest line produced there would always be UNKNOWN and block every lane's intake.
SKILL="$SCRIPT_DIR/../skills/portfolio-maintenance/SKILL.md"
# Read each section on its own: the same phrases under `## 1. Survey` would be the delegated
# surveyor's job, which cannot run the helper, so only `## 2. Select` may satisfy the pin.
section() { awk -v h="$1" '/^## /{on=(index($0,h)==1)} on' "$SKILL"; }
select_text=$(section "## 2. Select")
survey_text=$(section "## 1. Survey")
if [ -n "$select_text" ] && [ -n "$survey_text" ] &&
  grep -Fq '.claude/scripts/lane-draft-count.sh --lane <your namespace>' <<<"$select_text" &&
  grep -Fq 'open **no** draft but a hotfix.' <<<"$select_text" &&
  grep -Fq "own lane is \`UNKNOWN\` or \`OVER\`" <<<"$select_text" &&
  grep -Fq "Only on \`OVER\` may" <<<"$select_text" &&
  grep -Fq "\`UNKNOWN\` is an unread count, so it admits neither." <<<"$select_text" &&
  grep -Fq "more draft under *One more when nothing can move*" <<<"$select_text" &&
  grep -Fq "### One more when nothing can move" "$SCRIPT_DIR/../guides/work-selection.md" &&
  grep -Fq 'An unblocker is finishing work, so the per-lane bound does not block it' "$SCRIPT_DIR/../guides/cadence.md" &&
  ! grep -Fq 'lane-draft-count.sh' <<<"$survey_text"; then
  pass=$((pass + 1))
else
  echo "FAIL: \`## 2. Select\` must require a fail-closed lane-draft-count check before a new draft, and \`## 1. Survey\` must not delegate it" >&2
  fail=$((fail + 1))
fi

echo "lane-draft-count: $pass passed, $fail failed"
test_run_completed=1
[ "$fail" -eq 0 ]
