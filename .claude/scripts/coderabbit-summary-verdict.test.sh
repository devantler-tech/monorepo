#!/usr/bin/env bash
# test-inputs: .claude/agents/daily-maintainer.md .claude/agents/portfolio-surveyor.md
# test-inputs: .claude/guides/** .claude/plugin-consumption/agentic-engineering-surveyor-diff.md
# test-inputs: .claude/scripts/coderabbit-comment-verdict.sh
# test-inputs: .claude/scripts/coderabbit-comment-verdict.test.sh
# test-inputs: .claude/scripts/coderabbit-review-verdict.sh
# test-inputs: .claude/scripts/coderabbit-review-verdict.test.sh .claude/scripts/contract-text.sh
# test-inputs: .claude/scripts/fixtures/** .claude/scripts/local-review-payload.sh
# test-inputs: .claude/scripts/local-review-payload.test.sh .claude/scripts/local-review-verdict.sh
# test-inputs: .claude/scripts/local-review-verdict.test.sh .claude/scripts/managed-run-streak.sh
# test-inputs: .claude/scripts/managed-run-streak.test.sh .claude/scripts/pr-unresolved-threads.sh
# test-inputs: .claude/scripts/pr-unresolved-threads.test.sh
# test-inputs: .claude/scripts/required-gate-completeness.sh
# test-inputs: .claude/scripts/required-gate-completeness.test.sh
# test-inputs: .claude/scripts/review-no-gate-guard.sh .claude/scripts/review-no-gate-guard.test.sh
# test-inputs: .claude/scripts/review-provider-loop-contract.test.sh
# test-inputs: .claude/skills/portfolio-maintenance/SKILL.md .github/workflows/ci.yaml AGENTS.md
# coderabbit-summary-verdict.test.sh — RED/GREEN proof for coderabbit-summary-verdict.sh
# (monorepo#2653). Every negative case is paired with the ablation that isolates the conjunct
# deciding it, so a pass cannot come from the wrong check.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "${here}/../.." && pwd)"
tool="${here}/coderabbit-summary-verdict.sh"
fixtures="${here}/fixtures"
green_fixture="${fixtures}/coderabbit-summary-green-platform-4039.txt"
green_head="47702cc36a99d2a28b81793199cbae1c68819a60"
limited_fixture="${fixtures}/coderabbit-summary-rate-limited-platform-4041.txt"
limited_head="e1b1f5e8dbb367c0e6378fa040c1512921acb00c"
walkthrough_fixture="${fixtures}/coderabbit-summary-walkthrough-only-monorepo-2714.txt"
# The 2026-11 layout (monorepo#4803): the verdict line moved into a `recent_review_status` block
# near the top, while `recent_review` keeps the range header. Sanitised from platform#5830.
status_fixture="${fixtures}/coderabbit-summary-status-block-green-platform-5830.txt"
status_head="d5c7692eb5d2f816d14ee8b41d8a5afedf212365"
other_head="0123456789abcdef0123456789abcdef01234567"

tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -e abort inside an EXIT trap as exit 0, so require completion.
on_exit() {
  local status=$?
  rm -rf "${tmp}"
  if [ "${completed}" != 1 ]; then
    echo "coderabbit-summary-verdict.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
failures=0
checks=0

expect() { # expect <name> <want-rc> <want-line> <head> <input-file>
  local name="$1" want_rc="$2" want="$3" head="$4" input="$5" got rc
  checks=$((checks + 1))
  set +e
  got="$(bash "${tool}" --head "${head}" --input "${input}" 2>"${tmp}/stderr")"
  rc=$?
  set -e
  if [ "${rc}" != "${want_rc}" ] || [ "${got}" != "${want}" ]; then
    echo "FAIL ${name}: want rc=${want_rc} '${want}', got rc=${rc} '${got}' ($(cat "${tmp}/stderr"))" >&2
    failures=$((failures + 1))
  else
    echo "ok   ${name}"
  fi
}

for f in "${green_fixture}" "${limited_fixture}" "${walkthrough_fixture}" "${status_fixture}"; do
  [ -s "${f}" ] || {
    echo "FAIL fixture missing or empty: ${f}" >&2
    exit 1
  }
done

# RED: the predicate this replaces — summary marker plus "names the head" — ACCEPTS the
# rate-limit shell, because the shell carries a range header naming the full current head.
checks=$((checks + 1))
if grep -Fq 'summarize by coderabbit.ai' "${limited_fixture}" && grep -Fq "${limited_head}" "${limited_fixture}"; then
  echo "ok   RED: old names-the-head predicate would accept the rate-limit shell"
else
  echo "FAIL RED precondition: the rate-limit fixture no longer names its head" >&2
  failures=$((failures + 1))
fi

# GREEN on the real finding-free summary, at its own head only.
expect "real green summary at its head" 0 "GREEN" "${green_head}" "${green_fixture}"
expect "real green summary at another head" 1 "NONE range-other-head" "${other_head}" "${green_fixture}"

# The rate-limit shell is rejected by the did-not-run marker.
expect "real rate-limit shell naming the head" 1 "NONE did-not-run" "${limited_head}" "${limited_fixture}"
# Ablation: the same marker injected into the real green summary is what flips it.
{
  cat "${green_fixture}"
  printf '\n> ## Review limit reached\n'
} >"${tmp}/green-plus-limit.txt"
expect "green + did-not-run marker" 1 "NONE did-not-run" "${green_head}" "${tmp}/green-plus-limit.txt"

# A walkthrough that merely DISCUSSES review limits (a PR about them) is not a refusal.
awk '{ print } /<!-- walkthrough_start -->/ { print "This PR handles the Review limit reached shell and Review skipped states." }' \
  "${green_fixture}" >"${tmp}/green-walkthrough-mentions-limit.txt"
expect "green whose walkthrough mentions review limits" 0 "GREEN" "${green_head}" "${tmp}/green-walkthrough-mentions-limit.txt"

# A walkthrough-only summary is not a verdict, even when the head sha appears in it.
expect "real walkthrough-only summary" 1 "NONE no-recent-review" "${green_head}" "${walkthrough_fixture}"
{
  cat "${walkthrough_fixture}"
  printf '\nCommits: %s\n' "${green_head}"
} >"${tmp}/walkthrough-names-head.txt"
expect "walkthrough that names the head" 1 "NONE no-recent-review" "${green_head}" "${tmp}/walkthrough-names-head.txt"

# Ablation: deleting ONLY the verdict line from the real green summary is what flips it.
grep -vF 'No actionable comments were generated in the recent review' "${green_fixture}" >"${tmp}/no-verdict.txt"
expect "green minus verdict line" 1 "NONE no-verdict" "${green_head}" "${tmp}/no-verdict.txt"

# Ablation: deleting ONLY the range header is what flips it.
grep -vF 'Reviewing files that changed' "${green_fixture}" >"${tmp}/no-range.txt"
expect "green minus range header" 1 "NONE no-range" "${green_head}" "${tmp}/no-range.txt"

# A range header naming the head OUTSIDE the recent_review block does not count.
awk -v h="${green_head}" '
  /Reviewing files that changed/ { next }
  { print }
  /<!-- walkthrough_start -->/ { print "Reviewing files that changed from the base of the PR and between " h " and " h "." }
' "${green_fixture}" >"${tmp}/range-outside.txt"
expect "range header only in walkthrough" 1 "NONE no-range" "${green_head}" "${tmp}/range-outside.txt"

# Findings in the recent review are reported, never read as green.
sed 's/No actionable comments were generated in the recent review. 🎉/**Actionable comments posted: 2**/' \
  "${green_fixture}" >"${tmp}/findings.txt"
expect "recent review with findings" 1 "FINDINGS 2" "${green_head}" "${tmp}/findings.txt"

# A did-not-run marker stops a GREEN but never discards findings the same body carries
# (monorepo#2764): "rate limited" means the review may be incomplete, never that nothing is there.
# Both the structural marker and a prose marker are exercised; the finding-free control below keeps
# the marker's own rejection pinned so the two states are never collapsed.
{
  cat "${tmp}/findings.txt"
  printf '\n> ## Review limit reached\n'
} >"${tmp}/findings-plus-limit.txt"
expect "findings + prose did-not-run marker" 1 "FINDINGS 2" "${green_head}" "${tmp}/findings-plus-limit.txt"
{
  printf '<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->\n'
  cat "${tmp}/findings.txt"
} >"${tmp}/findings-plus-structural-limit.txt"
expect "findings + structural rate-limit marker" 1 "FINDINGS 2" "${green_head}" "${tmp}/findings-plus-structural-limit.txt"
{
  printf '<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->\n'
  cat "${green_fixture}"
} >"${tmp}/green-plus-structural-limit.txt"
expect "finding-free + structural rate-limit marker" 1 "NONE did-not-run" "${green_head}" "${tmp}/green-plus-structural-limit.txt"
# A zero-count recent review under a marker is still not green: zero findings from an incomplete run
# is not evidence of a clean one.
sed 's/No actionable comments were generated in the recent review. 🎉/**Actionable comments posted: 0**/' \
  "${green_fixture}" >"${tmp}/zero-findings.txt"
{
  cat "${tmp}/zero-findings.txt"
  printf '\n> ## Review limit reached\n'
} >"${tmp}/zero-plus-limit.txt"
expect "zero findings + did-not-run marker" 1 "NONE did-not-run" "${green_head}" "${tmp}/zero-plus-limit.txt"

# The 2026-11 layout (monorepo#4803): the verdict sits in `recent_review_status`, the range header
# stays in `recent_review`. RED before the fix: the real finding-free summary read `NONE no-verdict`.
verdict_line='No actionable comments were generated in the recent review.'
expect "status-block layout: real green summary at its head" 0 "GREEN" "${status_head}" "${status_fixture}"
expect "status-block layout: real green summary at another head" 1 "NONE range-other-head" "${other_head}" "${status_fixture}"
# The did-not-run markers still win over a status-block verdict, structural and prose alike.
{
  printf '<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->\n'
  cat "${status_fixture}"
} >"${tmp}/status-plus-structural-limit.txt"
expect "status-block layout + structural rate-limit marker" 1 "NONE did-not-run" "${status_head}" "${tmp}/status-plus-structural-limit.txt"
{
  cat "${status_fixture}"
  printf '\n> ## Review limit reached\n'
} >"${tmp}/status-plus-limit.txt"
expect "status-block layout + prose did-not-run marker" 1 "NONE did-not-run" "${status_head}" "${tmp}/status-plus-limit.txt"
# Findings in the status block are reported, never read as green, and survive a did-not-run marker.
sed "s/^${verdict_line}\$/**Actionable comments posted: 3**/" "${status_fixture}" >"${tmp}/status-findings.txt"
checks=$((checks + 1))
if grep -Fq '**Actionable comments posted: 3**' "${tmp}/status-findings.txt"; then echo "ok   status-block findings fixture built"; else
  echo "FAIL status-block findings fixture: the verdict line was not replaced" >&2
  failures=$((failures + 1))
fi
expect "status-block layout with findings" 1 "FINDINGS 3" "${status_head}" "${tmp}/status-findings.txt"
{
  cat "${tmp}/status-findings.txt"
  printf '\n> ## Review limit reached\n'
} >"${tmp}/status-findings-plus-limit.txt"
expect "status-block findings + did-not-run marker" 1 "FINDINGS 3" "${status_head}" "${tmp}/status-findings-plus-limit.txt"
sed "s/^${verdict_line}\$/**Actionable comments posted: 0**/" "${status_fixture}" >"${tmp}/status-zero.txt"
{
  cat "${tmp}/status-zero.txt"
  printf '\n> ## Review limit reached\n'
} >"${tmp}/status-zero-plus-limit.txt"
expect "status-block zero findings + did-not-run marker" 1 "NONE did-not-run" "${status_head}" "${tmp}/status-zero-plus-limit.txt"
# A zero in one supported block must never hide positive evidence in the other (#4820).
expect "status-block zero-only summary" 0 "GREEN" "${status_head}" "${tmp}/status-zero.txt"
awk '{ print } /<!-- recent_review_start -->/ { print "**Actionable comments posted: 3**" }' \
  "${tmp}/status-zero.txt" >"${tmp}/status-zero-recent-findings.txt"
expect "status zero cannot hide recent-review findings" 1 "FINDINGS 3" "${status_head}" "${tmp}/status-zero-recent-findings.txt"
awk '{ print } /<!-- recent_review_start -->/ { print "**Actionable comments posted: 0**" }' \
  "${tmp}/status-findings.txt" >"${tmp}/status-findings-recent-zero.txt"
expect "recent-review zero cannot hide status findings" 1 "FINDINGS 3" "${status_head}" "${tmp}/status-findings-recent-zero.txt"
{
  cat "${tmp}/status-zero-recent-findings.txt"
  printf '\n> ## Review limit reached\n'
} >"${tmp}/conflicting-counts-plus-limit.txt"
expect "cross-block findings survive a did-not-run marker" 1 "FINDINGS 3" "${status_head}" "${tmp}/conflicting-counts-plus-limit.txt"
awk '{ print } /<!-- recent_review_start -->/ { print "**Actionable comments posted: 0**"; print "**Actionable comments posted: 3**" }' \
  "${status_fixture}" >"${tmp}/recent-zero-then-findings.txt"
expect "first zero cannot hide later findings in one block" 1 "FINDINGS 3" "${status_head}" "${tmp}/recent-zero-then-findings.txt"
# Ablation: deleting ONLY the status-block verdict line is what flips the real summary.
grep -vxF "${verdict_line}" "${status_fixture}" >"${tmp}/status-no-verdict.txt"
expect "status-block layout minus verdict line" 1 "NONE no-verdict" "${status_head}" "${tmp}/status-no-verdict.txt"
# The verdict counts only inside the two review blocks: moved into the walkthrough, it is no verdict.
awk -v v="${verdict_line}" '
  /<!-- recent_review_status_start -->/ { st = 1 }
  /<!-- recent_review_status_end -->/   { st = 0 }
  st && $0 == v { next }
  { print }
  /<!-- walkthrough_start -->/ { print v }
' "${status_fixture}" >"${tmp}/status-verdict-in-walkthrough.txt"
expect "status-block verdict moved into the walkthrough" 1 "NONE no-verdict" "${status_head}" "${tmp}/status-verdict-in-walkthrough.txt"
# The range header is still read from `recent_review` only: a status-only summary has no range.
awk '/<!-- recent_review_start -->/ { skip = 1 } !skip { print } /<!-- recent_review_end -->/ { skip = 0 }' \
  "${status_fixture}" >"${tmp}/status-only.txt"
expect "status block without a recent_review block" 1 "NONE no-recent-review" "${status_head}" "${tmp}/status-only.txt"
awk -v h="${status_head}" '
  /Reviewing files that changed/ { next }
  { print }
  /<!-- recent_review_status_start -->/ { print "Reviewing files that changed from the base of the PR and between " h " and " h "." }
' "${status_fixture}" >"${tmp}/status-range-in-status.txt"
expect "status-block layout with the range header only in the status block" 1 "NONE no-range" "${status_head}" "${tmp}/status-range-in-status.txt"

# A body larger than a pipe buffer must be judged the same way. Piping it into an early-exiting
# `grep -q` under pipefail reports a match as a miss, which turned both of these into
# `not-a-summary`; for the did-not-run check that same miss would read a refusal as a green.
pad() {
  local i
  for i in $(seq 1 4000); do printf 'padding line %s abcdefghijklmnopqrstuvwxyz0123456789\n' "${i}"; done
}
{
  cat "${green_fixture}"
  pad
} >"${tmp}/big-green.txt"
expect "large green summary" 0 "GREEN" "${green_head}" "${tmp}/big-green.txt"
{
  cat "${green_fixture}"
  printf '\n> ## Review limit reached\n'
  pad
} >"${tmp}/big-limited.txt"
expect "large summary with a did-not-run marker" 1 "NONE did-not-run" "${green_head}" "${tmp}/big-limited.txt"

# Not a summary comment at all.
printf 'Reviewing files that changed from the base of the PR and between %s and %s.\n' "${green_head}" "${green_head}" >"${tmp}/plain.txt"
expect "non-summary body" 1 "NONE not-a-summary" "${green_head}" "${tmp}/plain.txt"

# Usage: an abbreviated head is refused rather than prefix-matched.
checks=$((checks + 1))
set +e
bash "${tool}" --head "${green_head:0:8}" --input "${green_fixture}" >/dev/null 2>&1
rc=$?
set -e
if [ "${rc}" = "2" ]; then echo "ok   abbreviated head refused"; else
  echo "FAIL abbreviated head: want rc=2, got ${rc}" >&2
  failures=$((failures + 1))
fi

# Stdin-only JSON mode (monorepo#3529). The surveyor's read-only guard admits a declared helper
# only as `--input -` with no other argument, so the head must travel on stdin. Without --head,
# stdin is one JSON object with exactly the keys `head` and `body`. Parity: every fixture x head
# pair judged through JSON must match the --head form exactly, so the modes cannot drift.
json_verdict() { # json_verdict <json-file> → prints "rc<TAB>output"
  local got rc
  set +e
  got="$(bash "${tool}" --input - <"$1" 2>/dev/null)"
  rc=$?
  set -e
  printf '%s\t%s\n' "${rc}" "${got}"
}
for f in "${green_fixture}" "${limited_fixture}" "${walkthrough_fixture}" "${status_fixture}" "${tmp}/status-zero-recent-findings.txt" "${tmp}/plain.txt"; do
  for h in "${green_head}" "${limited_head}" "${status_head}" "${other_head}"; do
    checks=$((checks + 1))
    jq -n --arg h "${h}" --rawfile b "${f}" '{head: $h, body: $b}' >"${tmp}/pair.json"
    set +e
    want="$(bash "${tool}" --head "${h}" --input "${f}" 2>/dev/null)"
    want_rc=$?
    set -e
    got="$(json_verdict "${tmp}/pair.json")"
    if [ "${got}" = "${want_rc}	${want}" ]; then
      echo "ok   json parity: $(basename "${f}") @ ${h:0:8} → ${want}"
    else
      echo "FAIL json parity: $(basename "${f}") @ ${h:0:8}: --head gave rc=${want_rc} '${want}', json gave '${got}'" >&2
      failures=$((failures + 1))
    fi
  done
done
# The parity loop must include a GREEN, or it could pass with the JSON mode judging nothing.
checks=$((checks + 1))
jq -n --arg h "${green_head}" --rawfile b "${green_fixture}" '{head: $h, body: $b}' >"${tmp}/green.json"
if [ "$(json_verdict "${tmp}/green.json")" = "0	GREEN" ]; then echo "ok   json mode reaches GREEN"; else
  echo "FAIL json mode did not reach GREEN on the real green summary" >&2
  failures=$((failures + 1))
fi
# Invalid JSON input is refused (exit 2), never judged: keys are exact and typed.
json_invalid() { # json_invalid <name> <json-text>
  checks=$((checks + 1))
  printf '%s' "$2" >"${tmp}/bad.json"
  if [ "$(json_verdict "${tmp}/bad.json")" = "2	" ]; then echo "ok   json refused: $1"; else
    echo "FAIL json not refused: $1 → $(json_verdict "${tmp}/bad.json")" >&2
    failures=$((failures + 1))
  fi
}
json_invalid "extra key" "{\"head\":\"${green_head}\",\"body\":\"x\",\"extra\":1}"
json_invalid "missing body" "{\"head\":\"${green_head}\"}"
json_invalid "missing head" '{"body":"x"}'
json_invalid "non-string body" "{\"head\":\"${green_head}\",\"body\":[]}"
json_invalid "abbreviated head" "{\"head\":\"${green_head:0:8}\",\"body\":\"x\"}"
json_invalid "multi-line head" "{\"head\":\"${green_head}\\nzz\",\"body\":\"x\"}"
json_invalid "array not object" '[]'
json_invalid "raw body without --head" 'not json at all'
json_invalid "two objects" "{\"head\":\"${green_head}\",\"body\":\"x\"}{\"head\":\"${green_head}\",\"body\":\"x\"}"
# A file path is not a JSON channel: without --head only `--input -` is accepted.
checks=$((checks + 1))
set +e
bash "${tool}" --input "${tmp}/green.json" >/dev/null 2>&1
rc=$?
set -e
if [ "${rc}" = "2" ]; then echo "ok   json mode refuses a file path"; else
  echo "FAIL json mode with a file path: want rc=2, got ${rc}" >&2
  failures=$((failures + 1))
fi

# The contract names the requirement and the helper, so a reader of either finds the other.
for surface in "${root}/.claude/guides/review-lanes.md" "${root}/.claude/agents/portfolio-surveyor.md"; do
  checks=$((checks + 1))
  if grep -Fq 'coderabbit-summary-verdict.sh' "${surface}" &&
    grep -Fq 'No actionable comments were generated in the recent review' "${surface}"; then
    echo "ok   contract: ${surface#"${root}"/} names the verdict line and the helper"
  else
    echo "FAIL contract: ${surface#"${root}"/} must name the verdict line and coderabbit-summary-verdict.sh" >&2
    failures=$((failures + 1))
  fi
done

completed=1
echo "coderabbit-summary-verdict: ${checks} checks, ${failures} failures"
[ "${failures}" -eq 0 ]
