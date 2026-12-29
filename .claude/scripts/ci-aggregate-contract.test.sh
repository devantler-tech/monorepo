#!/usr/bin/env bash
# test-inputs: **
# Exercise the repository-owned admission action against candidate workflow data.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
workflow="$root/.github/workflows/ci-aggregate-contract.yaml"
action="$root/.github/actions/pr-admission/action.yaml"
tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "ci-aggregate-contract.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT
fail() {
  echo "ci-aggregate-contract test: $*" >&2
  exit 1
}

[[ -f "$workflow" ]] || fail "independent aggregate workflow is missing"
[[ -f "$action" ]] || fail "repository-owned admission action is missing"
yq -r '.runs.steps[] | select(.name == "Require the aggregate to always run") | .run' "$action" >"$tmp/check.sh"
[[ -s "$tmp/check.sh" ]] || fail "admission checker is missing"

check() { CI_WORKFLOW="$tmp/ci.yaml" bash "$tmp/check.sh" >"$tmp/output" 2>&1; }
expect_success() { check || fail "expected success: $1"; }
expect_failure() { if check; then fail "expected rejection: $1"; fi; }

cat >"$tmp/ci.yaml" <<'YAML'
on:
  pull_request:
  merge_group:
jobs:
  changes:
    runs-on: ubuntu-latest
  filtered:
    needs: changes
    if: needs.changes.outputs.docs == 'true'
    runs-on: ubuntu-latest
  status:
    if: always()
    needs: [changes, filtered]
    runs-on: ubuntu-latest
YAML
expect_success "ordinary path-filtered jobs may skip"
# GitHub expression syntax is literal candidate data.
# shellcheck disable=SC2016
yq -i '.jobs.status.if = "${{ always() }}"' "$tmp/ci.yaml"
expect_success "explicit expression delimiters"

for condition in 'false' 'true' 'success()' 'always() && false' ''; do
  CONDITION="$condition" yq -i '.jobs.status.if = strenv(CONDITION)' "$tmp/ci.yaml"
  expect_failure "aggregate condition $condition"
done
yq -i '.jobs.status.if = false' "$tmp/ci.yaml"
expect_failure "boolean false"
yq -i 'del(.jobs.status.if)' "$tmp/ci.yaml"
expect_failure "implicit success condition"
yq -i 'del(.jobs.status)' "$tmp/ci.yaml"
expect_failure "missing aggregate"
printf 'jobs: [unterminated\n' >"$tmp/ci.yaml"
expect_failure "malformed candidate YAML"

# Wiring is independent of the status aggregate and reads the candidate as data.
[[ "$(yq -r '(.on | has("pull_request")) and (.on | has("merge_group"))' "$workflow")" == true ]] ||
  fail "PR and merge-group triggers are required"
[[ "$(yq -r '(.jobs.validate | has("needs")) or (.jobs.validate | has("if"))' "$workflow")" == false ]] ||
  fail "the independent job must not depend on or condition itself on other jobs"
[[ "$(yq -r '(.on.pull_request // {} | keys | length)' "$workflow")" == 0 ]] ||
  fail "the control must not be path- or branch-filtered"
[[ "$(yq -r '.jobs.validate.permissions.contents' "$workflow")" == read ]] ||
  fail "candidate access must be read-only"
yq -o=json '.' "$workflow" | jq -e '
  [.jobs.validate.steps[] | select(.uses != null)] as $actions |
  ($actions | length) == 2 and
  ($actions[0].uses | test("^actions/checkout@[0-9a-f]{40}$")) and
  $actions[0].with == {
    "repository":"${{ github.repository }}",
    "ref":"${{ github.workflow_sha }}",
    "path":"trusted",
    "persist-credentials":false
  } and
  $actions[1].uses == "./trusted/.github/actions/pr-admission" and
  $actions[1].with == {"candidate-sha":"${{ github.sha }}"} and
  all($actions[]; .if == null and (.["continue-on-error"] // false) == false)
' >/dev/null || fail "only the reviewed source may supply the admission action"
yq -o=json '.' "$action" | jq -e '
  .runs.using == "composite" and
  (.runs.steps | length) == 2 and
  all(.runs.steps[];
    .uses == null and .shell == "bash" and .if == null and (.["continue-on-error"] // false) == false) and
  .runs.steps[0].env == {
    "GH_TOKEN":"${{ github.token }}",
    "CANDIDATE_REPOSITORY":"${{ github.repository }}",
    "CANDIDATE_SHA":"${{ inputs.candidate-sha }}"
  } and
  .runs.steps[1].env == {"CI_WORKFLOW":"${{ runner.temp }}/candidate-ci.yaml"} and
  .inputs["candidate-sha"].required == true
' >/dev/null || fail "candidate collection must remain an API-only data read before the actual checker"
jq -e '. == {version:1,"timeout-minutes":10}' "$root/.github/pr-admission.json" >/dev/null ||
  fail "shared admission must retain a bounded product-owned execution budget"
budget=$(jq -er '."timeout-minutes"' "$root/.github/pr-admission.json")
[[ "$(yq -r '.jobs.validate."timeout-minutes"' "$workflow")" == "$budget" ]] ||
  fail "the workflow timeout must match the shared admission budget"
# #4788/#4789: inspect startup metadata after admission without giving the final
# aggregate a token. The separate reader executes only the pinned maintained action.
cat >"$tmp/startup.jq" <<'JQ'
.jobs as $jobs |
$jobs["workflow-startup"] as $reader |
$jobs["affected-tests"] as $tests |
$jobs["affected-plan"] as $plan |
$jobs["lint-repository"] as $lint |
($lint.with["linters-with-open-findings"] // "" | [splits("\\s+") | select(length > 0)]) as $open |
$jobs.status as $status |
($status.steps[0].uses) as $aggregate |
($status.steps[0].with["job-results"]) as $results |
($reader | type == "object") and
($reader | keys == ["name", "needs", "permissions", "runs-on", "steps", "timeout-minutes"]) and
$reader["runs-on"] == "ubuntu-24.04-arm" and
$reader["timeout-minutes"] == 10 and
$reader.permissions == {actions:"read"} and
($reader.needs | type == "array" and length > 0) and
($reader.needs | sort) == ([$jobs | to_entries[] |
  select(.key != "status" and .key != "workflow-startup" and (.value | has("if") | not)) | .key] | sort) and
($reader.needs | index("workflow-startup")) == null and
($reader.steps | length == 1) and
($reader.steps[0] | keys == ["name", "uses", "with"]) and
($aggregate | test("^devantler-tech/[.]github/actions/aggregate-job-checks@[0-9a-f]{40}$")) and
$reader.steps[0].uses == $aggregate and
$reader.steps[0].with == {
  "check-name":"Workflow startup snapshot",
  "check-workflow-startup":"true",
  "job-results":"success"
} and
$status.permissions == {} and
$status.name == "CI - Required Checks" and
($status | has("continue-on-error") | not) and
($status.steps[0] | keys == ["name", "uses", "with"]) and
$status["runs-on"] == "ubuntu-24.04-arm" and
$status.if == "always()" and
($status.needs | map(select(. == "workflow-startup")) | length) == 1 and
($status.needs | map(select(. == "affected-plan")) | length) == 1 and
($status.needs | map(select(. == "affected-tests")) | length) == 1 and
# #5396: both the PR and the queued merge must pass a whole-repository scan.
(.on | has("merge_group") and has("pull_request")) and
(.on.pull_request | keys == ["types"]) and
(.on.pull_request.types | contains(["opened", "synchronize", "reopened"])) and
($status.needs | index("lint-repository") != null) and
($lint.uses | test("^devantler-tech/[.]github/[.]github/workflows/validate-megalinter[.]yaml@[0-9a-f]{40}$")) and
($lint | keys == ["name", "permissions", "uses", "with"]) and
$lint.permissions == {contents:"read"} and
$lint.with.flavor == "cupcake" and
$lint.with["download-in-parallel"] == true and
($lint.with | keys - ["download-in-parallel", "flavor", "linters-with-open-findings", "required-linters"] == []) and
$lint.with["required-linters"] == "BASH_SHELLCHECK" and
($open - ["COPYPASTE_JSCPD", "EDITORCONFIG_EDITORCONFIG_CHECKER"] == []) and
# The aggregate reads one line and permits skips for path-filtered jobs.
($results | contains("\n") | not) and
($results | contains("${{ needs.lint-repository.result }}")) and
($results | contains("${{ needs.lint-repository.result == 'success' && 'success' || 'failure' }}")) and
$plan.permissions == {contents:"read"} and
$plan.outputs.matrix == "${{ steps.affected.outputs.matrix }}" and
($plan | has("if") or has("continue-on-error") | not) and
([$plan.steps[] | select(.id == "affected")] | length) == 1 and
all($plan.steps[]; (has("if") or has("continue-on-error") | not)) and
$tests.needs == "affected-plan" and
$tests.strategy.matrix == {include:"${{ fromJSON(needs.affected-plan.outputs.matrix) }}"} and
($tests | has("if") or has("continue-on-error") | not) and
($tests.steps | all(has("continue-on-error") | not)) and
($tests.steps[-1] | has("if") | not) and
($tests.steps | any((.run // "") | test("(?m)^bash [.]claude/scripts/run-affected-tests[.]sh --base "))) and
($status.steps | length == 1) and
($status.steps[0].with | has("check-workflow-startup") | not) and
($results | contains("${{ needs.workflow-startup.result }}")) and
($results | contains("${{ needs.affected-plan.result }}")) and
($results | contains("${{ needs.affected-tests.result }}")) and
($results | contains("${{ needs.affected-tests.result == 'success' && 'success' || 'failure' }}")) and
($results | contains("${{ needs.workflow-startup.result == 'success' && 'success' || 'failure' }}"))
JQ
yq -o=json '.' "$root/.github/workflows/ci.yaml" >"$tmp/startup.json"
jq -e -f "$tmp/startup.jq" "$tmp/startup.json" >/dev/null ||
  fail "startup inspection, affected tests and full lint must gate both PRs and queued merges"
jq 'del(.jobs["lint-repository"].with["linters-with-open-findings"])' "$tmp/startup.json" |
  jq -e -f "$tmp/startup.jq" >/dev/null || fail "clearing all remaining exceptions must be allowed"
for mutation in \
  'del(.on.merge_group)' \
  'del(.on.pull_request)' \
  '.on.pull_request.types = ["opened"]' \
  '.on.pull_request.paths = ["docs/**"]' \
  'del(.jobs["lint-repository"].with["required-linters"])' \
  '.jobs["lint-repository"].with["required-linters"] = ""' \
  '.jobs["lint-repository"].with["required-linters"] = "SPELL_CSPELL"' \
  '.jobs["lint-repository"].with["required-linters"] = "BASH_SHELLCHECK BASH_SHELLCHECK"' \
  '.jobs["lint-repository"].with["required-linters"] = ["BASH_SHELLCHECK"]' \
  '.jobs["lint-repository"].with["linters-with-open-findings"] += " BASH_SHELLCHECK"' \
  '.jobs["lint-repository"].with["linters-with-open-findings"] += " SPELL_CSPELL"' \
  '.jobs["lint-repository"].if = "github.event_name == \u0027pull_request\u0027"' \
  '.jobs["lint-repository"]["continue-on-error"] = true' \
  '.jobs["lint-repository"].permissions.contents = "write"' \
  '.jobs["lint-repository"].with.flavor = "go"' \
  'del(.jobs["lint-repository"].with["download-in-parallel"])' \
  '.jobs["lint-repository"].with["catalogue-fixture"] = true' \
  '.jobs.status.needs |= map(select(. != "lint-repository"))' \
  '.jobs.status.steps[0].with["job-results"] |= sub("needs[.]lint-repository[.]result =="; "github.ref ==")' \
  '.jobs.status.steps[0].with["job-results"] |= "success\n" + .' \
  'del(.jobs["workflow-startup"])' \
  '.jobs["workflow-startup"]["runs-on"] = "ubuntu-latest"' \
  '.jobs["workflow-startup"].needs = ["changes"]' \
  '.jobs["workflow-startup"].if = "success()"' \
  '.jobs["workflow-startup"].permissions.contents = "read"' \
  '.jobs["workflow-startup"].steps += [{run:"echo bypass"}]' \
  '.jobs["workflow-startup"].steps[0]."continue-on-error" = true' \
  '.jobs["workflow-startup"].steps[0].with["check-workflow-startup"] = "false"' \
  '.jobs["affected-tests"].if = "false"' \
  '.jobs["affected-tests"]."continue-on-error" = true' \
  '.jobs["affected-tests"].steps[-1]."continue-on-error" = true' \
  '.jobs["affected-tests"].steps[-1].run = "true"' \
  '.jobs["affected-tests"].steps[-1].if = "false"' \
  '.jobs["affected-tests"].strategy.matrix = {os:["ubuntu-latest"]}' \
  'del(.jobs["affected-plan"].outputs.matrix)' \
  '(.jobs["affected-plan"].steps[] | select(.id == "affected"))."continue-on-error" = true' \
  '.jobs.status.permissions.actions = "read"' \
  '.jobs.status.name = "Optional"' \
  '.jobs.status["continue-on-error"] = true' \
  '.jobs.status.steps[0].if = "false"' \
  '.jobs.status.steps[0]["continue-on-error"] = true' \
  '.jobs.status["runs-on"] = "ubuntu-latest"' \
  '.jobs.status.needs |= map(select(. != "affected-tests"))' \
  '.jobs.status.needs |= map(select(. != "workflow-startup"))' \
  '.jobs.status.steps[0].with["job-results"] |= (split("\n") | map(select(contains("==") | not)) | join("\n"))' \
  '.jobs.status.steps[0].with["job-results"] = "success"'; do
  jq "$mutation" "$tmp/startup.json" >"$tmp/mutated.json"
  mutation_status=0
  jq -e -f "$tmp/startup.jq" "$tmp/mutated.json" >/dev/null || mutation_status=$?
  [[ "$mutation_status" == 1 ]] ||
    fail "required CI must reject unsafe mutation without a checker error: $mutation (exit $mutation_status)"
done

# Exercise the exact workflow step and selector on a synthetic diff. An empty
# plan has one lightweight receipt, while each populated shard must run on both OSes.
jq -er '.jobs["affected-plan"].steps[] | select(.id == "affected") | .run' \
  "$tmp/startup.json" >"$tmp/plan.sh"
fixture="$tmp/plan"
mkdir -p "$fixture/.claude/scripts" "$fixture/.github/workflows"
touch "$fixture/.github/workflows/ci.yaml"
cp "$root/.claude/scripts/run-affected-tests.sh" "$fixture/.claude/scripts/"
touch "$fixture/.claude/scripts/"{agent-telemetry,worktree-cleanup,sample}.test.sh
git -C "$fixture" init -q -b main
git -C "$fixture" add -- .github/workflows/ci.yaml .claude/scripts/run-affected-tests.sh \
  .claude/scripts/agent-telemetry.test.sh .claude/scripts/worktree-cleanup.test.sh \
  .claude/scripts/sample.test.sh
git -C "$fixture" -c user.email=ci@example.invalid -c user.name="CI fixture" \
  -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm base
base=$(git -C "$fixture" rev-parse HEAD)

plan() {
  : >"$tmp/matrix"
  (
    cd "$fixture"
    BASE_SHA="$1" GITHUB_OUTPUT="$tmp/matrix" AFFECTED_SHARDS=5 \
      TELEMETRY_SUITE=.claude/scripts/agent-telemetry.test.sh \
      CLEANUP_SUITE=.claude/scripts/worktree-cleanup.test.sh bash "$tmp/plan.sh"
  ) >"$tmp/plan.log" 2>&1
}
plan "$base" || fail "empty test selection failed"
sed -n 's/^matrix=//p' "$tmp/matrix" | jq -e '.[0] == {os:"ubuntu-24.04-arm",shard:0} and length == 1' \
  >/dev/null || fail "an empty selection must produce one lightweight receipt"
printf 'exit 0\n' >"$fixture/.claude/scripts/agent-telemetry.test.sh"
printf 'exit 0\n' >"$fixture/.claude/scripts/sample.sh"
plan "$base" || fail "populated test selection failed"
sed -n 's/^matrix=//p' "$tmp/matrix" | jq -e '
  sort_by(.os,.shard) == [
    {os:"macos-latest",shard:1}, {os:"macos-latest",shard:2},
    {os:"ubuntu-24.04-arm",shard:1}, {os:"ubuntu-24.04-arm",shard:2}
  ]
' >/dev/null || fail "the matrix must run only populated shards on both OSes"
mkdir -p "$fixture/.claude/scripts/portal-view-go"
printf 'module portal\n' >"$fixture/.claude/scripts/portal-view-go/go.mod"
printf 'package portal\n' >"$fixture/.claude/scripts/portal-view-go/portal_test.go"
plan "$base" || fail "portal viewer test selection failed"
sed -n 's/^matrix=//p' "$tmp/matrix" | jq -e '
  (map(select(.os == "ubuntu-24.04").shard) | length) == 1 and
  (map(select(.os == "ubuntu-24.04-arm").shard) | length) >= 1 and
  (map(select(.os == "macos-latest").shard) | sort) ==
    (map(select(.os != "macos-latest").shard) | sort)
' >/dev/null || fail "the portal viewer's tests must run on the Linux runner that has Chrome"
if plan non-existent-base; then fail "test planning accepted an unavailable base"; fi
[[ ! -s "$tmp/matrix" ]] || fail "test planning published a matrix after a failed selection"

completed=1
echo "ci-aggregate-contract: OK"
