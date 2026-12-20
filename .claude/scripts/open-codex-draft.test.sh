#!/usr/bin/env bash
# test-inputs: .claude/scripts/branch-op-lock.sh .claude/scripts/lane-draft-count.sh
# test-inputs: .claude/plugin-consumption/agent-instances.json AGENTS.md .claude/guides/github-artifacts.md
set -euo pipefail

here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp=$(mktemp -d)
finished=0
cleanup() {
  local status=$?
  rm -rf "$tmp"
  if [[ "$finished" == 0 && "$status" == 0 ]]; then
    printf 'draft intake tests aborted before completion\n' >&2
    status=1
  fi
  exit "$status"
}
trap cleanup EXIT

root="$tmp/checkout"
scripts="$root/.claude/scripts"
mkdir -p "$scripts" "$root/.claude/plugin-consumption" "$tmp/bin"
git -C "$root" init -q
cp "$here/"{open-codex-draft.sh,branch-op-lock.sh,lane-draft-count.sh} "$scripts/"
cp "$here/../plugin-consumption/agent-instances.json" "$root/.claude/plugin-consumption/"
export FIXTURE="$tmp"
export PATH="$tmp/bin:$PATH"

cat >"$scripts/forge-read.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$2" in
orgs/devantler-tech)
  printf '[{"public_repos":1,"total_private_repos":0}]\n'
  printf '[[{"name":"demo","archived":false}]]\n'
  ;;
repos/devantler-tech/demo/pulls*)
  if [[ -f "$FIXTURE/unreadable" ]]; then exit 1; fi
  jq -nc --argjson count "$(cat "$FIXTURE/count")" '
    [[range(0; $count) | {
      node_id: "draft-\(.)", draft: true, user: {login: "devantler"}, head: {
        ref: "codex/draft-\(.)", repo: {full_name: "devantler-tech/demo"}
      }, base: {repo: {full_name: "devantler-tech/demo"}}
    }]]
  '
  ;;
*) exit 2 ;;
esac
STUB

cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
"api user") printf '%s\n' "${TEST_ACTOR:-devantler}" ;;
"pr create")
  printf '%s\n' "$@" >>"$FIXTURE/writes"
  for ((attempt = 0; attempt < 100; attempt++)); do
    [[ -f "$FIXTURE/release-write" ]] && break
    sleep 0.1
  done
  [[ -f "$FIXTURE/release-write" ]]
  count=$(cat "$FIXTURE/count")
  printf '%s\n' "$((count + 1))" >"$FIXTURE/count"
  ;;
*) exit 2 ;;
esac
STUB
chmod +x "$scripts/forge-read.sh" "$tmp/bin/gh"
# shellcheck disable=SC2016 # Verify shell metacharacters survive as literal title text.
title='fix: a title with "quotes" and $literal'
printf 'Pull request body\n' >"$tmp/body file.md"

open_external_draft() {
  bash "$scripts/open-codex-draft.sh" another-owner/demo main codex/fix "$title" "$tmp/body file.md"
}

open_portfolio_draft() {
  bash "$scripts/open-codex-draft.sh" devantler-tech/demo main "codex/$1" "$title" "$tmp/body file.md"
}

expect_refused() {
  local expected=$1 message=$2 status=0
  shift 2
  : >"$tmp/writes"
  "$@" >"$tmp/out" 2>"$tmp/errors" || status=$?
  [[ "$status" == "$expected" && ! -s "$tmp/writes" ]]
  grep -Fq "$message" "$tmp/errors"
}

wait_for_file() {
  local attempt
  for ((attempt = 0; attempt < 100; attempt++)); do
    [[ -s "$1" ]] && return 0
    sleep 0.1
  done
  printf 'fixture did not reach %s\n' "${1##*/}" >&2
  return 1
}

expect_refused 2 'expected a Devantler Tech repository' open_external_draft
TEST_ACTOR=unregistered expect_refused 2 'not registered for Codex' open_portfolio_draft fix
printf '21\n' >"$tmp/count"
expect_refused 1 'verdict=OVER' open_portfolio_draft fix
touch "$tmp/unreadable"
expect_refused 2 'verdict=UNKNOWN' open_portfolio_draft fix
rm "$tmp/unreadable"

# An inherited fixture or alternate registry must never turn OVER into admission.
printf '[]\n' >"$tmp/fixture.json"
LANE_DRAFTS_JSON="$tmp/fixture.json" AGENT_INSTANCES_FILE="$tmp/not-a-registry" \
  LANE_FORGE_READ="$tmp/not-a-reader" expect_refused 1 'verdict=OVER' open_portfolio_draft fix

# The first caller is allowed at 20. The second must count again after the first
# write, even though the number was still 20 when the second caller started.
printf '20\n' >"$tmp/count"
open_portfolio_draft first >"$tmp/first.out" 2>"$tmp/first.err" &
first_pid=$!
wait_for_file "$tmp/writes"
[[ -d "$root/.git/devantler-branch-op.lock" && "$(cat "$tmp/count")" == 20 ]]
(
  printf 'started\n' >"$tmp/second-started"
  open_portfolio_draft second
) >"$tmp/second.out" 2>"$tmp/second.err" &
second_pid=$!
wait_for_file "$tmp/second-started"
touch "$tmp/release-write"
second_status=0
wait "$first_pid"
wait "$second_pid" || second_status=$?
[[ "$second_status" == 1 && "$(cat "$tmp/count")" == 21 ]]
grep -Fq 'verdict=OVER' "$tmp/second.err"
[[ "$(grep -c '^--draft$' "$tmp/writes")" == 1 ]]
grep -Fxq -- "--title=$title" "$tmp/writes"
grep -Fxq -- "--body-file=$tmp/body file.md" "$tmp/writes"

# An unexpected zero from the counter without a complete receipt must stay closed.
printf 'printf "lane=codex drafts= cap=20 verdict=WITHIN\\n"\n' >"$scripts/lane-draft-count.sh"
expect_refused 2 'did not return a valid admission' open_portfolio_draft fix

grep -Fq 'including interactive Codex goals' "$here/../../AGENTS.md"
grep -Fq 'open-codex-draft.sh devantler-tech/REPO BASE codex/HEAD TITLE BODY_FILE' \
  "$here/../guides/github-artifacts.md"
finished=1
printf 'Draft admission, refusal, and concurrent caller tests passed.\n'
