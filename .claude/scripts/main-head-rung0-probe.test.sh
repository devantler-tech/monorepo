#!/usr/bin/env bash
# test-inputs: AGENTS.md .claude/guides/cadence.md .github/workflows/ci.yaml
# Tests for main-head-rung0-probe.sh (monorepo#3623, monorepo#4518, monorepo#5721).
#
# A stub `gh` on PATH serves one fixture directory per case: head.json for `commits/<branch>`,
# checks.json for the head's check runs, runs.json for its workflow runs, branches.json for a
# repository's branch list, org.json / repos.json for the organization census, and heads.json
# for its batched default-branch refs. A file in a
# `<repo>/` subdirectory overrides the shared one for that repository. A missing file is a failed
# read. The cases that motivated the probe are the two a check-run-only read calls clean: a failed
# workflow with no jobs beside zero check runs, and the same beside a green check run.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tool="${here}/main-head-rung0-probe.sh"
tmp="$(mktemp -d)"

mkdir -p "${tmp}/bin" "${tmp}/fx"
export STUB_JQ
STUB_JQ="$(command -v jq)"
cat >"${tmp}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = api ] || exit 1
path=""
slurp=0
filter=""
query=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    graphql | repos/* | orgs/*) path="$1" ;;
    --slurp) slurp=1 ;;
    --jq) filter="$2"; shift ;;
    -f) query="${2#query=}"; shift ;;
  esac
  shift
done
[ -n "${STUB_LOG:-}" ] && printf '%s\n' "${path}" >>"${STUB_LOG}"
repo=""
case "${path}" in repos/*/*) repo="${path#repos/*/}"; repo="${repo%%/*}" ;; esac
case "${path}" in
  graphql) f=heads.json ;;
  orgs/*/repos\?*) f=repos.json ;;
  orgs/*) f=org.json ;;
  */check-runs\?*) f=checks.json ;;
  */actions/runs\?head_sha=*) f=runs.json ;;
  */branches\?per_page=1) f=branches.json ;;
  */commits/*) f=head.json ;;
  *) exit 1 ;;
esac
# The first head cannot finish until the second repository reaches its workflow read.
wait_for_read() {
  local deadline=$((SECONDS + 10))
  until [ -f "$1" ]; do
    [ "${SECONDS}" -lt "${deadline}" ] || return 1
    sleep 0.1
  done
}
barrier="${STUB_DIR}/read-barrier"
if [ -d "${barrier}" ]; then
  case "${repo}/${f}" in
    zeta/head.json)
      : >"${barrier}/zeta-started"
      wait_for_read "${barrier}/alpha-runs" || exit 1
      ;;
    alpha/runs.json)
      wait_for_read "${barrier}/zeta-started" || exit 1
      : >"${barrier}/alpha-runs"
      ;;
  esac
fi
file="${STUB_DIR}/${f}"
if [ -n "${repo}" ]; then
  [ ! -f "${STUB_DIR}/${repo}/${f}.missing" ] || exit 1
  if [ -f "${STUB_DIR}/${repo}/${f}" ]; then file="${STUB_DIR}/${repo}/${f}"; fi
fi
[ -f "${file}" ] || exit 1
if [ "${path}" = graphql ]; then
  [[ "${query}" == *'name: "alpha") { nameWithOwner ref(qualifiedName: "refs/heads/main")'* ]]
  [[ "${query}" == *'name: "beta") { nameWithOwner ref(qualifiedName: "refs/heads/trunk")'* ]]
  [[ "${query}" != *'name: "old"'* ]]
fi
if [ -n "${filter}" ]; then
  "${STUB_JQ}" -r "${filter}" "${file}"
elif [ "${slurp}" = 1 ]; then
  if ! "${STUB_JQ}" -cs . "${file}" 2>/dev/null; then cat "${file}"; fi
else
  cat "${file}"
fi
STUB
chmod +x "${tmp}/bin/gh"

sha="0123456789abcdef0123456789abcdef01234567"
head_ok="{\"sha\":\"${sha}\"}"
check_ok='{"id":62000000001,"name":"Lint","status":"completed","conclusion":"success"}'
check_red='{"id":62000000002,"name":"Build","status":"completed","conclusion":"failure"}'
check_skip='{"id":62000000003,"name":"Docs","status":"completed","conclusion":"skipped"}'
# run <workflow_id> <path> <event> <run_number> <status> <conclusion|null> [<check_suite_id>] [<head_branch>]
run() {
  local id=$((22000000000 + $1 * 100 + $4)) c="$6" s="" branch="${8:-main}"
  [ "${c}" = null ] || c="\"${c}\""
  [ -z "${7:-}" ] || s=",\"check_suite_id\":$7"
  printf '{"id":%s,"workflow_id":%s,"name":"w%s","path":"%s","event":"%s","head_branch":"%s","run_number":%s,"status":"%s","conclusion":%s%s}' \
    "${id}" "$1" "$1" "$2" "$3" "${branch}" "$4" "$5" "${c}" "${s}"
}
# suite_check <id> <name> <conclusion> <check_suite_id> — a check run an Actions workflow run created
suite_check() { printf '{"id":%s,"name":"%s","status":"completed","conclusion":"%s","check_suite":{"id":%s}}' "$1" "$2" "$3" "$4"; }
ci=.github/workflows/ci.yaml
rel=.github/workflows/release.yaml
run_ok="$(run 1 "${ci}" push 7 completed success)"
# A workflow that fails validation before creating a job: completed, failed, and no check run.
run_nojob_red="$(run 2 "${rel}" push 3 completed failure)"
run_startup="$(run 3 .github/workflows/scan.yaml push 1 completed startup_failure)"
run_busy="$(run 1 "${ci}" push 8 in_progress null)"
checks() {
  local n="$1"
  shift
  local IFS=,
  printf '{"total_count":%s,"check_runs":[%s]}' "${n}" "$*"
}
runs() {
  local n="$1"
  shift
  local IFS=,
  printf '{"total_count":%s,"workflow_runs":[%s]}' "${n}" "$*"
}

fixture() { # fixture <name> <head|-> <checks|-> <runs|->  ("-" leaves the file out: a failed read)
  local d="${tmp}/fx/$1"
  mkdir -p "${d}"
  [ "$2" = - ] || printf '%s\n' "$2" >"${d}/head.json"
  [ "$3" = - ] || printf '%s\n' "$3" >"${d}/checks.json"
  [ "$4" = - ] || printf '%s\n' "$4" >"${d}/runs.json"
}

fixture green "${head_ok}" "$(checks 2 "${check_ok}" "${check_skip}")" "$(runs 1 "${run_ok}")"
fixture zero-checks-nojob-red "${head_ok}" "$(checks 0)" "$(runs 1 "${run_nojob_red}")"
fixture green-check-beside-nojob-red "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 2 "${run_ok}" "${run_nojob_red}")"
fixture startup-failure "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 2 "${run_ok}" "${run_startup}")"
fixture red-check "${head_ok}" "$(checks 2 "${check_ok}" "${check_red}")" "$(runs 1 "${run_ok}")"
fixture red-check-truncated-runs "${head_ok}" "$(checks 1 "${check_red}")" "$(runs 3 "${run_ok}")"
fixture zero-checks-zero-runs "${head_ok}" "$(checks 0)" "$(runs 0)"
fixture zero-checks-green-run "${head_ok}" "$(checks 0)" "$(runs 1 "${run_ok}")"
fixture green-checks-zero-runs "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 0)"
fixture truncated-checks "${head_ok}" "$(checks 150 "${check_ok}")" "$(runs 1 "${run_ok}")"
fixture truncated-runs "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 2 "${run_ok}")"
fixture unfinished "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 2 "${run_ok}" "${run_busy}")"
fixture head-malformed '{"sha":"not-a-sha"}' "$(checks 1 "${check_ok}")" "$(runs 1 "${run_ok}")"
fixture checks-unreadable "${head_ok}" - "$(runs 1 "${run_ok}")"
fixture runs-unreadable "${head_ok}" "$(checks 1 "${check_ok}")" -
fixture red-run-checks-unreadable "${head_ok}" - "$(runs 1 "${run_nojob_red}")"
fixture red-check-runs-unreadable "${head_ok}" "$(checks 1 "${check_red}")" -
fixture checks-invalid-json "${head_ok}" '{ broken' "$(runs 1 "${run_ok}")"
fixture runs-invalid-json "${head_ok}" "$(checks 1 "${check_ok}")" '{ broken'
fixture runs-wrong-shape "${head_ok}" "$(checks 1 "${check_ok}")" '{"total_count":1,"jobs":[]}'
fixture runs-ungroupable "${head_ok}" "$(checks 1 "${check_ok}")" \
  '{"total_count":1,"workflow_runs":[{"id":22000000107,"name":"CI","head_branch":"main","status":"completed","conclusion":"failure"}]}'
# Each page reports the inventory total. All rows must count, and each ID must count once.
fixture two-pages "${head_ok}" "$(checks 2 "${check_ok}")
$(checks 2 "${check_skip}")" "$(runs 2 "${run_ok}")
$(runs 2 "${run_busy}")"
fixture excess-checks "${head_ok}" "$(checks 1 "${check_ok}")
$(checks 1 "${check_skip}")" "$(runs 1 "${run_ok}")"
# A repeated row can mask an omitted row even when the fetched count matches every page total.
fixture duplicate-checks "${head_ok}" "$(checks 2 "${check_ok}")
$(checks 2 "${check_ok}")" "$(runs 1 "${run_ok}")"
fixture duplicate-runs "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 2 "${run_ok}")
$(runs 2 "${run_ok}")"
fixture changed-check-total "${head_ok}" "$(checks 2 "${check_ok}")
$(checks 3 "${check_skip}")" "$(runs 1 "${run_ok}")"
fixture changed-run-total "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 2 "${run_ok}")
$(runs 1 "${run_busy}")"
fixture missing-check-id "${head_ok}" "$(checks 1 "$(jq -c 'del(.id)' <<<"${check_ok}")")" "$(runs 1 "${run_ok}")"
fixture malformed-check-id "${head_ok}" "$(checks 1 "$(jq -c '.id |= tostring' <<<"${check_ok}")")" "$(runs 1 "${run_ok}")"
fixture missing-run-id "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 1 "$(jq -c 'del(.id)' <<<"${run_ok}")")"
fixture malformed-run-id "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 1 "$(jq -c '.id = 0' <<<"${run_ok}")")"
fixture red-run-duplicate-checks "${head_ok}" "$(checks 2 "${check_ok}")
$(checks 2 "${check_ok}")" "$(runs 1 "${run_nojob_red}")"
fixture red-check-changed-run-total "${head_ok}" "$(checks 1 "${check_red}")" "$(runs 2 "${run_ok}")
$(runs 1 "${run_busy}")"
# Superseding (Codex on #4518): only a later run of the SAME workflow and event clears a failure.
fixture superseded-failure "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "$(run 4 digest.yaml schedule 10 completed failure)" "$(run 4 digest.yaml schedule 11 completed success)")"
fixture later-failure "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "$(run 4 digest.yaml schedule 11 completed failure)" "$(run 4 digest.yaml schedule 10 completed success)")"
fixture other-event-does-not-supersede "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "$(run 4 digest.yaml schedule 10 completed failure)" "$(run 4 digest.yaml workflow_dispatch 11 completed success)")"
fixture other-workflow-does-not-supersede "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "$(run 4 digest.yaml push 10 completed failure)" "$(run 5 other.yaml push 11 completed success)")"
# A cancelled run has no verdict (monorepo#4527, the unifi head): a LATER successful run of the same
# workflow at the head replaces it whatever its event. Nothing else clears a cancelled run.
cancelled_push="$(run 1 "${ci}" push 9 completed cancelled)"
fixture cancelled-then-green-other-event "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${cancelled_push}" "$(run 1 "${ci}" workflow_dispatch 10 completed success)")"
fixture cancelled-alone "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 1 "${cancelled_push}")"
fixture cancelled-then-red-other-event "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${cancelled_push}" "$(run 1 "${ci}" workflow_dispatch 10 completed failure)")"
fixture cancelled-then-unfinished-other-event "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${cancelled_push}" "$(run 1 "${ci}" workflow_dispatch 10 in_progress null)")"
fixture cancelled-after-green-other-event "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${cancelled_push}" "$(run 1 "${ci}" workflow_dispatch 8 completed success)")"
fixture cancelled-then-green-other-workflow "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${cancelled_push}" "$(run 5 other.yaml workflow_dispatch 10 completed success)")"
# monorepo#4814 (the platform head after #5825 merged): a cancelled merge-queue run has no verdict and
# never re-runs at the head, so it is dropped. Only `cancelled` merge_group runs: a failed merge-group
# run, a cancelled run of any other event, and a FAILED job inside the cancelled run still count.
mg_cancel="$(run 1 "${ci}" merge_group 20 completed cancelled 77)"
fixture merge-group-cancelled "${head_ok}" \
  "$(checks 3 "${check_ok}" "$(suite_check 62000000004 Deploy success 77)" "$(suite_check 62000000005 Watch cancelled 77)")" \
  "$(runs 2 "${mg_cancel}" "$(run 6 validate-main.yaml push 4 completed success)")"
fixture merge-group-failed "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 1 "$(run 1 "${ci}" merge_group 20 completed failure)")"
fixture merge-group-cancelled-failed-job "${head_ok}" \
  "$(checks 2 "${check_ok}" "$(suite_check 62000000006 Heal failure 77)")" "$(runs 1 "${mg_cancel}")"
fixture merge-group-cancelled-beside-red-push "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${mg_cancel}" "$(run 1 "${ci}" push 21 completed failure)")"
# monorepo#4529: an earlier genuine failure survives anything that is not a later qualifying
# success of the same workflow and event. Filtering happens BEFORE the latest run is chosen, so a
# cancellation, a pending run or a non-deciding conclusion can never stand in for the failure.
red_push="$(run 1 "${ci}" push 7 completed failure)"
fixture failure-cancel-other-event-green "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 3 "${red_push}" "$(run 1 "${ci}" push 8 completed cancelled)" "$(run 1 "${ci}" workflow_dispatch 9 completed success)")"
fixture failure-then-pending "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${red_push}" "$(run 1 "${ci}" push 8 in_progress null)")"
fixture failure-then-skipped "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${red_push}" "$(run 1 "${ci}" push 8 completed skipped)")"
fixture failure-then-neutral "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${red_push}" "$(run 1 "${ci}" push 8 completed neutral)")"
fixture failure-cancel-same-event-green "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 3 "${red_push}" "$(run 1 "${ci}" push 8 completed cancelled)" "$(run 1 "${ci}" push 9 completed success)")"
fixture failure-skipped-then-green "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 3 "${red_push}" "$(run 1 "${ci}" push 8 completed skipped)" "$(run 1 "${ci}" push 9 completed success)")"
fixture green-then-skipped "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "$(run 1 "${ci}" push 7 completed success)" "$(run 1 "${ci}" push 8 completed skipped)")"
# A check run an Actions workflow run created is judged through that run, so superseding covers it
# too (the cloudflare head, 2026-10-25: a failed dispatch re-run green kept weekly pacing off through
# the failed run's job check). A check run of any other suite still counts on its own.
fixture superseded-failure-job-check "${head_ok}" \
  "$(checks 2 "$(suite_check 62000000007 check failure 501)" "$(suite_check 62000000008 check success 502)")" \
  "$(runs 2 "$(run 4 probe.yaml workflow_dispatch 1 completed failure 501)" "$(run 4 probe.yaml workflow_dispatch 2 completed success 502)")"
fixture live-failure-job-check "${head_ok}" \
  "$(checks 1 "$(suite_check 62000000007 check failure 501)")" \
  "$(runs 1 "$(run 4 probe.yaml workflow_dispatch 1 completed failure 501)")"
# A failed job in a run that is still in progress has no workflow verdict yet, so it stays breakage.
fixture failed-job-run-in-progress "${head_ok}" \
  "$(checks 1 "$(suite_check 62000000007 check failure 501)")" \
  "$(runs 1 "$(run 4 probe.yaml workflow_dispatch 1 in_progress null 501)")"
fixture red-check-other-suite "${head_ok}" \
  "$(checks 2 "$(suite_check 62000000009 Build failure 777)" "$(suite_check 62000000008 check success 502)")" \
  "$(runs 1 "$(run 4 probe.yaml workflow_dispatch 2 completed success 502)")"

# Another branch can share the exact same SHA, workflow and event as main.
managed=dynamic/dependency-graph/auto-submission
main_dynamic="$(run 7 "${managed}" dynamic 1 completed success)"
other_dynamic="$(run 7 "${managed}" dynamic 2 completed failure 607 "example/shop")"
other_check="$(suite_check 62000000010 DependencyGraph failure 607)"
fixture red-on-other-branch "${head_ok}" "$(checks 2 "${check_ok}" "${other_check}")" \
  "$(runs 2 "${main_dynamic}" "${other_dynamic}")"
fixture green-on-other-branch "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${red_push}" "$(run 1 "${ci}" push 10 completed success 608 "example/shop")")"
fixture only-other-branch "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 1 "${other_dynamic}")"
fixture only-other-branch-checks "${head_ok}" "$(checks 1 "${other_check}")" \
  "$(runs 2 "${main_dynamic}" "${other_dynamic}")"
fixture independent-red-with-other-branch "${head_ok}" "$(checks 2 "${check_red}" "${other_check}")" \
  "$(runs 2 "${main_dynamic}" "${other_dynamic}")"
fixture ambiguous-suite "${head_ok}" "$(checks 2 "${check_ok}" "${other_check}")" \
  "$(runs 2 "$(run 7 "${managed}" dynamic 1 in_progress null 607)" "${other_dynamic}")"
unattributed_run="$(jq -c '.head_branch = null' <<<"${other_dynamic}")"
fixture unproven-branch "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${main_dynamic}" "${unattributed_run}")"
fixture unproven-job-branch "${head_ok}" "$(checks 2 "${check_ok}" "${other_check}")" \
  "$(runs 2 "${main_dynamic}" "${unattributed_run}")"
fixture default-branch-queue "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${run_ok}" "$(run 1 "${ci}" merge_group 20 completed failure 609 "gh-readonly-queue/main/pr-51-${sha}")")"
fixture other-branch-queue "${head_ok}" "$(checks 1 "${check_ok}")" \
  "$(runs 2 "${run_ok}" "$(run 1 "${ci}" merge_group 20 completed failure 609 "gh-readonly-queue/release/pr-51-${sha}")")"

# A failed head read is UNKNOWN unless the branch list proves the repository empty.
fixture head-unreadable - "$(checks 1 "${check_ok}")" "$(runs 1 "${run_ok}")"
fixture head-unreadable-branches-exist - "$(checks 1 "${check_ok}")" "$(runs 1 "${run_ok}")"
printf '[{"name":"main"}]\n' >"${tmp}/fx/head-unreadable-branches-exist/branches.json"
fixture empty-repo - - -
printf '[]\n' >"${tmp}/fx/empty-repo/branches.json"

cases=0
failures=0
pass() { echo "ok   $1"; }
flunk() {
  echo "FAIL $1" >&2
  failures=$((failures + 1))
}
probe_in() { # probe_in <fixture> [args…] — the tool's stdout; its exit status in ${rc}
  local fx="$1"
  shift
  set +e
  got="$(STUB_LOG="${log:-/dev/null}" STUB_DIR="${tmp}/fx/${fx}" PATH="${tmp}/bin:${PATH}" bash "${tool}" "$@" 2>/dev/null)"
  rc=$?
  set -e
}
expect() { # expect <fixture> <want-rc> <want-substring> — against --repo devantler-tech/monorepo
  cases=$((cases + 1))
  probe_in "$1" --repo devantler-tech/monorepo
  if [ "${rc}" = "$2" ] && [[ "${got}" == *"$3"* ]]; then
    pass "$1"
  else flunk "$1: rc=${rc} (want $2), output: ${got} (want: $3)"; fi
}

expect green 0 "sha=${sha} checks=2 runs=1 OK"
expect zero-checks-nojob-red 1 "BREAKAGE workflow:${rel}=failure"
expect green-check-beside-nojob-red 1 "BREAKAGE workflow:${rel}=failure"
expect startup-failure 1 'workflow:.github/workflows/scan.yaml=startup_failure'
expect red-check 1 'BREAKAGE check:Build=failure'
expect red-check-truncated-runs 1 'BREAKAGE check:Build=failure'
expect zero-checks-zero-runs 2 'UNKNOWN no-check-runs'
expect zero-checks-green-run 2 'UNKNOWN no-check-runs'
expect green-checks-zero-runs 2 'UNKNOWN no-workflow-runs'
expect truncated-checks 2 'UNKNOWN truncated check_runs fetched=1 total=150'
expect truncated-runs 2 'UNKNOWN truncated workflow_runs fetched=1 total=2'
expect unfinished 0 'OK'
expect head-malformed 2 'UNKNOWN malformed head'
expect checks-unreadable 2 'UNKNOWN read-failed check-runs'
expect runs-unreadable 2 'UNKNOWN read-failed workflow-runs'
expect red-run-checks-unreadable 1 "BREAKAGE workflow:${rel}=failure"
expect red-check-runs-unreadable 1 'BREAKAGE check:Build=failure'
expect checks-invalid-json 2 'UNKNOWN malformed check_runs'
expect runs-invalid-json 2 'UNKNOWN malformed workflow_runs'
expect runs-wrong-shape 2 'UNKNOWN malformed workflow_runs'
expect runs-ungroupable 2 'UNKNOWN malformed conclusions'
expect two-pages 0 'checks=2 runs=2 OK'
expect excess-checks 2 'UNKNOWN truncated check_runs fetched=2 total=1'
expect duplicate-checks 2 'UNKNOWN duplicate check_runs IDs'
expect duplicate-runs 2 'UNKNOWN duplicate workflow_runs IDs'
expect changed-check-total 2 'UNKNOWN inconsistent check_runs page totals'
expect changed-run-total 2 'UNKNOWN inconsistent workflow_runs page totals'
expect missing-check-id 2 'UNKNOWN malformed check_runs IDs'
expect malformed-check-id 2 'UNKNOWN malformed check_runs IDs'
expect missing-run-id 2 'UNKNOWN malformed workflow_runs IDs'
expect malformed-run-id 2 'UNKNOWN malformed workflow_runs IDs'
expect red-run-duplicate-checks 1 "BREAKAGE workflow:${rel}=failure"
expect red-check-changed-run-total 1 'BREAKAGE check:Build=failure'
expect superseded-failure 0 'OK'
expect later-failure 1 'BREAKAGE workflow:digest.yaml=failure'
expect other-event-does-not-supersede 1 'BREAKAGE workflow:digest.yaml=failure'
expect other-workflow-does-not-supersede 1 'BREAKAGE workflow:digest.yaml=failure'
expect cancelled-then-green-other-event 0 'runs=2 OK'
expect cancelled-alone 1 "BREAKAGE workflow:${ci}=cancelled"
expect cancelled-then-red-other-event 1 "BREAKAGE workflow:${ci}=cancelled,workflow:${ci}=failure"
expect cancelled-then-unfinished-other-event 1 "BREAKAGE workflow:${ci}=cancelled"
expect cancelled-after-green-other-event 1 "BREAKAGE workflow:${ci}=cancelled"
expect cancelled-then-green-other-workflow 1 "BREAKAGE workflow:${ci}=cancelled"
expect merge-group-cancelled 0 'checks=3 runs=2 OK'
expect merge-group-failed 1 "BREAKAGE workflow:${ci}=failure"
expect merge-group-cancelled-failed-job 1 'BREAKAGE check:Heal=failure'
expect merge-group-cancelled-beside-red-push 1 "BREAKAGE workflow:${ci}=failure"
expect failure-cancel-other-event-green 1 "BREAKAGE workflow:${ci}=failure"
expect failure-then-pending 1 "BREAKAGE workflow:${ci}=failure"
expect failure-then-skipped 1 "BREAKAGE workflow:${ci}=failure"
expect failure-then-neutral 1 "BREAKAGE workflow:${ci}=failure"
expect failure-cancel-same-event-green 0 'runs=3 OK'
expect failure-skipped-then-green 0 'runs=3 OK'
expect green-then-skipped 0 'runs=2 OK'
expect superseded-failure-job-check 0 'checks=2 runs=2 OK'
expect live-failure-job-check 1 'BREAKAGE workflow:probe.yaml=failure'
expect failed-job-run-in-progress 1 'BREAKAGE check:check=failure'
expect red-check-other-suite 1 'BREAKAGE check:Build=failure'
expect red-on-other-branch 0 'checks=2 runs=2 OK'
expect green-on-other-branch 1 "BREAKAGE workflow:${ci}=failure"
expect only-other-branch 2 'UNKNOWN no-workflow-runs'
expect only-other-branch-checks 2 'UNKNOWN no-check-runs'
expect independent-red-with-other-branch 1 'BREAKAGE check:Build=failure'
expect ambiguous-suite 1 'BREAKAGE check:DependencyGraph=failure'
expect unproven-branch 2 'UNKNOWN unproven workflow-run branch'
expect unproven-job-branch 1 'BREAKAGE check:DependencyGraph=failure'
expect default-branch-queue 1 "BREAKAGE workflow:${ci}=failure"
expect other-branch-queue 0 'checks=1 runs=2 OK'
expect head-unreadable 2 'UNKNOWN read-failed head'
expect head-unreadable-branches-exist 2 'UNKNOWN read-failed head'
expect empty-repo 0 'RUNG0 devantler-tech/monorepo EMPTY'

# Two repositories print one line each, in order.
cases=$((cases + 1))
probe_in green --repo devantler-tech/a --repo devantler-tech/b
if [ "${rc}" = 0 ] && [ "$(grep -c ' OK$' <<<"${got}")" = 2 ]; then
  pass "two repositories, one line each"
else flunk "two repositories: rc=${rc} output: ${got}"; fi

# The rendezvous requires overlapping reads. The timeout only bounds a failed rendezvous.
cases=$((cases + 1))
fixture overlapping-reads "${head_ok}" "$(checks 2 "${check_ok}" "${check_skip}")" "$(runs 1 "${run_ok}")"
mkdir "${tmp}/fx/overlapping-reads/read-barrier"
probe_in overlapping-reads --repo devantler-tech/zeta --repo devantler-tech/alpha
want="RUNG0 devantler-tech/zeta sha=${sha} checks=2 runs=1 OK
RUNG0 devantler-tech/alpha sha=${sha} checks=2 runs=1 OK"
if [ "${rc}" = 0 ] && [ "${got}" = "${want}" ]; then
  pass "overlapping repository reads retain report order and completeness"
else
  flunk "overlapping repository reads: rc=${rc}, output: ${got}"
fi

# The workflow-run read is the one that catches a failed zero-job workflow: prove it is made at the head.
cases=$((cases + 1))
log="${tmp}/gh.log"
: >"${log}"
probe_in green --repo devantler-tech/monorepo
if grep -qx "repos/devantler-tech/monorepo/actions/runs?head_sha=${sha}&per_page=100" "${log}" &&
  grep -qx "repos/devantler-tech/monorepo/commits/${sha}/check-runs?per_page=100" "${log}" &&
  grep -qx "repos/devantler-tech/monorepo/commits/main" "${log}"; then
  pass "reads check runs and workflow runs at the resolved head"
else flunk "head reads: $(tr '\n' ' ' <"${log}")"; fi
log=""

# --- The organization census (Codex on #4518: the census is the live org, not the map) ------------
org_ok='{"public_repos":2,"total_private_repos":1}'
repo_row() { printf '{"name":"%s","archived":%s,"default_branch":"%s"}' "$1" "$2" "$3"; }
census() { # census <name> <org|-> <repos|->
  local d="${tmp}/fx/$1"
  fixture "$1" "${head_ok}" "$(checks 1 "${check_ok}")" "$(runs 1 "${run_ok}")"
  [ "$2" = - ] || printf '%s\n' "$2" >"${d}/org.json"
  [ "$3" = - ] || printf '%s\n' "$3" >"${d}/repos.json"
}
three="[$(repo_row alpha false main),$(repo_row beta false trunk),$(repo_row old true main)]"
census org-complete "${org_ok}" "${three}"
mkdir -p "${tmp}/fx/org-complete/beta"
runs 1 "$(run 1 "${ci}" push 7 completed success 610 trunk)" >"${tmp}/fx/org-complete/beta/runs.json"
census org-all-archived '{"public_repos":1,"total_private_repos":0}' "[$(repo_row old true main)]"
census org-truncated '{"public_repos":3,"total_private_repos":1}' "${three}"
census org-private-count-hidden '{"public_repos":3,"total_private_repos":null}' "${three}"
census org-unreadable - "${three}"
census org-repos-unreadable "${org_ok}" -
census org-repos-malformed "${org_ok}" '[{"name":"alpha"}]'
census org-bad-name '{"public_repos":1,"total_private_repos":0}' "[$(repo_row 'a b' false main)]"
census org-one-red "${org_ok}" "${three}"
mkdir -p "${tmp}/fx/org-one-red/beta"
runs 1 "$(run 2 "${rel}" push 3 completed failure 611 trunk)" >"${tmp}/fx/org-one-red/beta/runs.json"
census org-one-empty "${org_ok}" "${three}"
mkdir -p "${tmp}/fx/org-one-empty/beta"
: >"${tmp}/fx/org-one-empty/beta/head.json.missing"
printf '[]\n' >"${tmp}/fx/org-one-empty/beta/branches.json"
for fixture_name in org-batched-heads org-batched-partial; do
  census "${fixture_name}" "${org_ok}" "${three}"
  mkdir -p "${tmp}/fx/${fixture_name}/beta"
  cp "${tmp}/fx/org-complete/beta/runs.json" "${tmp}/fx/${fixture_name}/beta/runs.json"
done
graphql_ref() {
  printf '{"nameWithOwner":"devantler-tech/%s","ref":{"name":"%s","prefix":"refs/heads/","target":{"oid":"%s"}}}' "$1" "$2" "${sha}"
}
printf '{"data":{"r0":%s,"r1":%s}}\n' "$(graphql_ref alpha main)" "$(graphql_ref beta trunk)" >"${tmp}/fx/org-batched-heads/heads.json"
printf '{"data":{"r0":%s,"r1":%s}}\n' "$(graphql_ref alpha main)" "$(graphql_ref beta staging)" >"${tmp}/fx/org-batched-partial/heads.json"
# Two pages of repositories must both count toward the total.
census org-two-pages '{"public_repos":3,"total_private_repos":0}' \
  "[$(repo_row alpha false main),$(repo_row beta false main)]
[$(repo_row gamma false main)]"

expect_org() { # expect_org <fixture> <want-rc> <want-substring> [<must-not-contain>]
  cases=$((cases + 1))
  log="${tmp}/gh.log"
  : >"${log}"
  probe_in "$1" --org devantler-tech
  if [ "${rc}" = "$2" ] && [[ "${got}" == *"$3"* ]] && { [ -z "${4:-}" ] || [[ "${got}" != *"$4"* ]]; }; then
    pass "org: $1"
  else flunk "org: $1: rc=${rc} (want $2), output: ${got} (want: $3${4:+, without: $4})"; fi
}
expect_org org-complete 0 'RUNG0-ORG devantler-tech repos=3 live=2' 'devantler-tech/old'
cases=$((cases + 1))
if grep -qx 'repos/devantler-tech/beta/commits/trunk' "${log}" && [ "$(grep -c '^RUNG0 ' <<<"${got}")" = 2 ]; then
  pass "org: each live repository is probed on its default branch, archived ones skipped"
else flunk "org default branches: $(tr '\n' ' ' <"${log}") / ${got}"; fi
expect_org org-truncated 2 'UNKNOWN truncated repos fetched=3 total=4' 'RUNG0 '
cases=$((cases + 1))
if ! grep -q '^repos/' "${log}"; then
  pass "org: an unproven list probes no repository"
else flunk "org: truncated list still probed: $(tr '\n' ' ' <"${log}")"; fi
expect_org org-private-count-hidden 2 'UNKNOWN malformed org-count' 'RUNG0 '
expect_org org-unreadable 2 'UNKNOWN read-failed org' 'RUNG0 '
expect_org org-repos-unreadable 2 'UNKNOWN read-failed repos' 'RUNG0 '
expect_org org-repos-malformed 2 'UNKNOWN malformed repos' 'RUNG0 '
expect_org org-bad-name 2 'UNKNOWN unsupported-name' 'RUNG0 '
expect_org org-one-red 1 "RUNG0 devantler-tech/beta sha=${sha} checks=1 runs=1 BREAKAGE workflow:${rel}=failure"
expect_org org-one-empty 0 'RUNG0 devantler-tech/beta EMPTY'
expect_org org-batched-heads 0 "RUNG0 devantler-tech/beta sha=${sha} checks=1 runs=1 OK"
cases=$((cases + 1))
if [ "$(grep -cx graphql "${log}")" = 1 ] && ! grep -Eq '^repos/.*/commits/(main|trunk)$' "${log}"; then
  pass "org: one GraphQL read replaces both REST head reads"
else flunk "org batched heads: $(tr '\n' ' ' <"${log}")"; fi
expect_org org-batched-partial 0 "RUNG0 devantler-tech/beta sha=${sha} checks=1 runs=1 OK"
cases=$((cases + 1))
if grep -qx 'repos/devantler-tech/beta/commits/trunk' "${log}" && ! grep -qx 'repos/devantler-tech/alpha/commits/main' "${log}"; then
  pass "org: a mismatched branch falls back to REST for only that repository"
else flunk "org batched fallback: $(tr '\n' ' ' <"${log}")"; fi
expect_org org-all-archived 0 'RUNG0-ORG devantler-tech repos=1 live=0' 'RUNG0 '
expect_org org-two-pages 0 'repos=3 live=3'
log=""

# Usage errors are UNKNOWN (exit 2) and never reach the forge.
log="${tmp}/gh.log"
for args in "" "--repo" "--repo someone-else/monorepo" "--repo devantler-tech/.." "--repo devantler-tech/a/b" "--bogus" \
  "--org" "--org someone-else" "--org devantler-tech --repo devantler-tech/a" "--repo devantler-tech/a --org devantler-tech" \
  "--org devantler-tech --org devantler-tech"; do
  cases=$((cases + 1))
  : >"${log}"
  # shellcheck disable=SC2086 # the cases are word lists on purpose
  probe_in green ${args}
  if [ "${rc}" = 2 ] && [ ! -s "${log}" ]; then
    pass "usage error: '${args}'"
  else flunk "usage error '${args}': rc=${rc}, forge reads: $(wc -l <"${log}")"; fi
done

# Count jq invocations for complete inputs, independent of host timing.
export REAL_JQ JQ_COUNT_LOG
REAL_JQ="$(command -v jq)"
JQ_COUNT_LOG="${tmp}/jq.log"
cat >"${tmp}/bin/jq" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' jq >>"${JQ_COUNT_LOG}"
exec "${REAL_JQ}" "$@"
STUB
chmod +x "${tmp}/bin/jq"
repo_args=()
for repo in a b c d e f g h; do repo_args+=(--repo "devantler-tech/${repo}"); done
for repo_count in 1 8; do
  cases=$((cases + 1))
  : >"${JQ_COUNT_LOG}"
  probe_in green "${repo_args[@]:0:$((repo_count * 2))}"
  jq_calls="$(wc -l <"${JQ_COUNT_LOG}")"
  if [ "${rc}" = 0 ] && [ "$(grep -c ' OK$' <<<"${got}")" = "${repo_count}" ] && [ "${jq_calls}" -eq 1 ]; then
    pass "${repo_count} green repositories use ${jq_calls} jq processes"
  else flunk "${repo_count} green repositories: rc=${rc}, ${jq_calls} jq processes, output: ${got}"; fi
done

cases=$((cases + 1))
mkdir -p "${tmp}/fx/green/a" "${tmp}/fx/green/b"
cp "${tmp}/fx/checks-invalid-json/checks.json" "${tmp}/fx/green/a/checks.json"
cp "${tmp}/fx/green-check-beside-nojob-red/runs.json" "${tmp}/fx/green/b/runs.json"
probe_in green --repo devantler-tech/a --repo devantler-tech/b --repo devantler-tech/c
if [ "${rc}" = 1 ] &&
  [[ "${got}" == *"RUNG0 devantler-tech/a UNKNOWN malformed check_runs"* ]] &&
  [[ "${got}" == *"RUNG0 devantler-tech/b sha=${sha} checks=2 runs=2 BREAKAGE workflow:${rel}=failure"* ]] &&
  [[ "${got}" == *"RUNG0 devantler-tech/c sha=${sha} checks=2 runs=1 OK"* ]]; then
  pass "malformed evidence stays with its repository"
else
  flunk "malformed evidence affected other repositories: rc=${rc}, output: ${got}"
fi

rm -rf "${tmp}"
if [ "${failures}" -gt 0 ]; then
  echo "main-head-rung0-probe tests: FAIL (${failures} of ${cases})" >&2
  exit 1
fi
echo "main-head-rung0-probe tests: PASS (${cases} cases)"
