#!/usr/bin/env bash
# test-inputs: .claude/scripts/test-fixture-lib.shlib
# test-inputs: .claude/guides/** .claude/guides/git-and-worktrees.md
# test-inputs: .claude/scripts/contract-text.sh .claude/scripts/security-advisory-sweep.sh
# test-inputs: .claude/scripts/security-advisory-sweep.test.sh
# test-inputs: .claude/scripts/shared-checkout-freshness.sh
# test-inputs: .claude/scripts/shared-checkout-freshness.test.sh
# test-inputs: .claude/scripts/worktree-lane-sweep.sh .claude/scripts/worktree-lane-sweep.test.sh
# test-inputs: .claude/skills/portfolio-maintenance/SKILL.md .github/workflows/ci.yaml AGENTS.md
# gh-json-read.test.sh — RED/GREEN coverage for gh-json-read.sh (monorepo#2692).
#
# The cases that matter most are the fail-closed ones: a rejected or failed read must never print
# anything a caller could count, because an empty result reads exactly like "nothing matched".
#
# Fixtures are hermetic: a fake `gh` on PATH replays a scripted exit status, stdout and stderr,
# so the real CLI is never invoked.

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/gh-json-read.sh"
REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
CONSTITUTION="${AGENTS_FILE:-$REPO_ROOT/.claude/guides/merge-policy.md}"

# shellcheck source-path=SCRIPTDIR source=test-fixture-lib.shlib
. "$SCRIPT_DIR/test-fixture-lib.shlib" || exit 1
test_require_script_for_jq "$SCRIPT"

FIX=$(test_fixture_directory) || exit 1
test_run_completed=0
trap 'test_fixture_exit "$?" "$FIX" "$test_run_completed" "${0##*/}"' EXIT
mkdir "$FIX/bin"
pass=0
fail=0

# The fake gh records its arguments and replays FAKE_RC / FAKE_OUT / FAKE_ERR.
cat >"$FIX/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_ARGS"
[ -n "${FAKE_OUT-}" ] && printf '%s' "$FAKE_OUT"
[ -n "${FAKE_ERR-}" ] && printf '%s\n' "$FAKE_ERR" >&2
exit "${FAKE_RC:-0}"
EOF
chmod +x "$FIX/bin/gh"

# run <rc> <stdout> <stderr> <args…> — sets RC, OUT, ERR for the helper's result.
run() {
  local rc=$1 out=$2 err=$3
  shift 3
  RC=0
  PATH="$FIX/bin:$PATH" FAKE_RC="$rc" FAKE_OUT="$out" FAKE_ERR="$err" FAKE_ARGS="$FIX/args" \
    "$SCRIPT" "$@" >"$FIX/out" 2>"$FIX/err" || RC=$?
  OUT=$(cat "$FIX/out")
  ERR=$(cat "$FIX/err")
}

check() {
  local name=$1
  shift
  if "$@"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $name (rc=$RC out=[$OUT] err=[$ERR])" >&2
  fi
}

# A rejected request must never leave output a caller could count.
rejected() {
  [[ $RC == 2 && -z $OUT && $ERR == *"$1"* ]]
}

received() {
  [[ $RC == 0 && $OUT == "$1" ]]
}

filter_refused() {
  [[ $RC == 2 && ! -e $FIX/args ]]
}

# 1. The measured incident: an unknown field makes gh exit 1 with nothing on stdout.
run 1 "" 'Unknown JSON field: "headRefName"' search prs --json number,headRefName
check "rejected field is UNKNOWN" test "$RC" = 2
check "rejected field prints nothing to count" test -z "$OUT"
check "rejected field names the exit status" grep -Fq "UNKNOWN gh-exit=1" <<<"$ERR"
check "rejected field surfaces gh's reason" grep -Fq "Unknown JSON field" <<<"$ERR"

# 2. A genuine empty result stays a result.
run 0 "[]" "" search prs --json number
check "genuine empty is success" test "$RC" = 0
check "genuine empty passes []" test "$OUT" = "[]"

# 3. Results pass through unchanged, and the arguments reach gh unchanged.
run 0 '[{"number":1},{"number":2}]' "" search prs --owner devantler-tech --json number
check "results pass through" received '[{"number":1},{"number":2}]'
args=$(tr '\n' ' ' <"$FIX/args")
check "arguments reach gh" test "$args" = "search prs --owner devantler-tech --json number "

# 4. A failure that still prints JSON (gh api on a 404) is not a result.
run 1 '{"message":"Not Found","status":"404"}' "gh: Not Found (HTTP 404)" api repos/x/y/pulls
check "error body is UNKNOWN" test "$RC" = 2
check "error body is not passed on" test -z "$OUT"

# 5. Exit 0 with nothing printed is not "zero results".
run 0 "" "" api repos/x/y/pulls
check "silent success is UNKNOWN" rejected empty-output
run 0 $' \n\t \n' "" api repos/x/y/pulls
check "whitespace-only success is UNKNOWN" rejected empty-output

# 6. Exit 0 with a truncated payload is not JSON.
run 0 '[{"number":1},{"numb' "" api repos/x/y/pulls
check "truncated payload is UNKNOWN" rejected not-json

# 7. --paginate concatenates one document per page; that is still JSON.
run 0 '[{"n":1}][{"n":2}]' "" api repos/x/y/pulls --paginate
check "paginated pages are success" received '[{"n":1}][{"n":2}]'

# 8. Filters produce text the helper cannot check, so they are refused before gh runs.
for flag in --jq --jq=.x -q --template --template=x -t; do
  rm -f "$FIX/args"
  run 0 "[]" "" pr list --json number "$flag"
  check "refuses $flag" filter_refused
done

# 9. No arguments is a usage error, never a silent success.
run 0 "[]" ""
check "no arguments is a usage error" rejected ""

# 10. The contract names this helper where the vocabulary rule lives, so the rule has a tool.
guide=$(cat "$CONSTITUTION")
check "the merge-policy guide names the helper" grep -Fq ".claude/scripts/gh-json-read.sh" <<<"$guide"

# 11. The merge-confirmation rule accepts "in the merge queue" as success, so the read that answers
#     it must sit beside the rule (monorepo#5143): with only `--json state,mergedAt` there, runs added
#     the GraphQL-only `isInMergeQueue` to it and voided the whole read (23 sessions, 11-08..11-22).
#     The paragraph runs from the exit-0 rule to the `merged`-field warning; an empty cut fails.
confirm_paragraph=$(awk '
  /A merge command.s exit `0` is not a merge/ { on=1 }
  on { print }
  on && /there is NO `merged` field/ { exit }
' <<<"$guide")
has_queue_query() {
  [[ $confirm_paragraph == *'mergeQueueEntry{state position}'* && $confirm_paragraph == *'gh api graphql'* ]]
}
check "the merge-confirmation paragraph is found" grep -Fq "there is NO \`merged\` field" <<<"$confirm_paragraph"
check "the merge-confirmation paragraph names the merge-queue GraphQL read" has_queue_query

echo "gh-json-read: $pass passed, $fail failed"
test_run_completed=1
[ "$fail" -eq 0 ]
