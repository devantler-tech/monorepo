#!/usr/bin/env bash
# test-inputs: .claude/agents/daily-maintainer.md .claude/agents/portfolio-surveyor.md
# test-inputs: .claude/guides/** .claude/plugin-consumption/agentic-engineering-surveyor-diff.md
# test-inputs: .claude/scripts/coderabbit-review-verdict.sh
# test-inputs: .claude/scripts/coderabbit-review-verdict.test.sh
# test-inputs: .claude/scripts/coderabbit-summary-verdict.sh
# test-inputs: .claude/scripts/coderabbit-summary-verdict.test.sh .claude/scripts/contract-text.sh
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
# coderabbit-comment-verdict.test.sh — behavioural proof for coderabbit-comment-verdict.sh
# (monorepo#3008). The real-comment fixtures pin the shapes CodeRabbit actually produced; the
# synthetic cases pin each protection, and every negative case asserts its exact reason so a case
# cannot pass by failing for the wrong cause.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tool="${here}/coderabbit-comment-verdict.sh"
fixtures="${here}/fixtures/coderabbit-replies"
head="0123456789abcdef0123456789abcdef01234567"
other="89abcdef0123456789abcdef0123456789abcdef"
rate_limit='<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->'
reply_marker='<!-- This is an auto-generated reply by CodeRabbit -->'

tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -e abort inside an EXIT trap as exit 0, so require completion.
on_exit() {
  local status=$?
  rm -rf "${tmp}"
  if [ "${completed}" != 1 ]; then
    echo "coderabbit-comment-verdict.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
failures=0
checks=0

# Eight saved replies share the opening analysis block. The two probe reviews also
# quote the same paths. Restore these as plain text, including the original line breaks.
fixture() {
  local name=$1 expected=$2 path paths opening rendered="$tmp/$1"
  for path in probe-paths.txt opening.txt "$name"; do
    if [ ! -s "$fixtures/$path" ]; then
      echo "FAIL fixture missing or empty: $path" >&2
      return 1
    fi
  done

  opening=$(<"$fixtures/opening.txt") || return 1
  paths=$(<"$fixtures/probe-paths.txt") || return 1
  if ! jq -Rsj --arg opening "$opening" --arg paths "$paths" '
      $opening + "\n\n" + (split("{{probe paths}}") | join($paths)
        | split("{{join}}\n") | join("")
        | split("{{space}}\n") | join(" ")
        | gsub("\\{\\{uri:(?<text>[^}]+)\\}\\}"; .text | @uri))
    ' "$fixtures/$name" >"$rendered"; then
    echo "FAIL cannot assemble reply: $name" >&2
    return 1
  fi
  # Each checksum and byte count comes from the original, complete reply.
  if [ "$(cksum <"$rendered")" != "$expected" ]; then
    echo "FAIL reconstructed reply differs from saved sample: $name" >&2
    return 1
  fi
  cat "$rendered"
}

payload() { # payload <body> [head] [author]
  jq -n --arg body "$1" --arg head "${2:-${head}}" --arg author "${3:-coderabbitai[bot]}" \
    '{head:$head, author:$author, body:$body}'
}

expect() { # expect <name> <want-rc> <want-line> <payload>
  checks=$((checks + 1))
  local got rc=0
  got="$(printf '%s' "$4" | bash "${tool}" --input - 2>"${tmp}/stderr")" || rc=$?
  if [ "${rc}" != "$2" ] || [ "${got}" != "$3" ]; then
    echo "FAIL $1: want rc=$2 '$3', got rc=${rc} '${got}' ($(cat "${tmp}/stderr"))" >&2
    failures=$((failures + 1))
  else
    echo "ok   $1"
  fi
}

reply() { # reply <prose...> -> a CodeRabbit reply body
  printf '%s\n' "${reply_marker}" "$@"
}

# --- Real comments, at the heads they reviewed -------------------------------------------------
h3316="ed7bb238485ce8f395a54841d80ec5db70558617"
h2998="c615dfa69a41c204216ac87fb497794a79553afa"
h6930="a333b570d11d9b6aa6118dda7d01665233f59bfe"
b6930="74e55d72cbfabe967fd5bab00c618f241d33e316"
h3051="992a93caecd1e5a2babe7a6613e467253c2a7cdb"
c3316="$(fixture i-reviewed-3316.txt "1707526726 4111")"
c2998="$(fixture tail-verdict-2998.txt "3500221633 4604")"
c6930="$(fixture full-review-6930.txt "3677187856 6175")"
c3051="$(fixture no-sha-3051.txt "1708313733 1904")"

expect "platform#3316 'I reviewed <sha>' + 'I found no actionable issues'" 0 GREEN "$(payload "${c3316}" "${h3316}")"
expect "monorepo#2998 verdict at the tail, sha on the opening line" 0 GREEN "$(payload "${c2998}" "${h2998}")"
expect "ksail#6930 'Full review is complete for <sha> against <base>'" 0 GREEN "$(payload "${c6930}" "${h6930}")"
expect "ksail#6930 judged at its BASE sha is another head" 1 "NONE other-head" "$(payload "${c6930}" "${b6930}")"
expect "platform#3316 judged at a later head is stale" 1 "NONE other-head" "$(payload "${c3316}" "${other}")"
expect "platform#3051 verdict naming no sha is never a green" 1 "NONE no-sha" "$(payload "${c3051}" "${h3051}")"

# Findings delivered as a conversational reply (monorepo#3004): no review object, no thread, no
# `Actionable comments posted:` marker. Both separator styles CodeRabbit used are real comments.
h3002="b562e9c64d01a0731b62d731dc6a0430fc8f4ec4"
h3312="1cbc9b53feff1c98a77d2a19a2cebe8cfca16e01"
f3002="$(fixture finding-3002.txt "290827009 3172")"
f3312="$(fixture finding-heading-3312.txt "3714747347 2367")"
expect "monorepo#3002 bold '**P2 — …**' reply is a finding" 1 "FINDINGS 1" "$(payload "${f3002}" "${h3002}")"
expect "platform#3312 heading '### P1: …' reply is a finding" 1 "FINDINGS 1" "$(payload "${f3312}" "${h3312}")"

# --- Wording family: the structure decides, not the sentence ----------------------------------
for pair in \
  "I reviewed \`${head}\`.|I found no actionable issues." \
  "I reviewed exact head \`${head}\`.|I found no actionable issues." \
  "Reviewed exact head \`${head}\`.|No findings." \
  "Reviewed \`${head}\`.|No new findings." \
  "I completed a static review at \`${head}\`.|I found no new correctness issue." \
  "I reviewed \`${head}\`.|I found no blocking issue in this revision." \
  "Reviewed pull request \`#42\` at \`${head:0:8}\`.|I found no actionable issues."; do
  opening="${pair%%|*}"
  verdict_line="${pair#*|}"
  expect "wording: ${opening%% \`*} … / ${verdict_line}" 0 GREEN \
    "$(payload "$(reply "\`@devantler\` ${opening}" "" "${verdict_line}")")"
done
expect "verdict on the same line as the opening" 0 GREEN \
  "$(payload "$(reply "\`@devantler\` Reviewed \`${head}\`. No findings.")")"

# --- Protections -------------------------------------------------------------------------------
expect "spoofed author with the same body" 1 "NONE not-coderabbit" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "No findings.")" "${head}" "devantler")"
expect "summary comment is not a reply (its own helper judges it)" 1 "NONE not-a-reply" \
  "$(payload "$(printf '%s\n' '<!-- This is an auto-generated comment: summarize by coderabbit.ai -->' \
    "I reviewed \`${head}\`." 'No findings.')")"
expect "acknowledgement shell carries no verdict" 1 "NONE no-verdict" \
  "$(payload "$(reply '<!-- CodeRabbit review command invocation: v2:abc -->' \
    '✅ Action performed' '' 'Review finished.')")"
expect "rate-limit marker blocks the green" 1 "NONE did-not-run" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "No findings." "$rate_limit")")"
expect "the Action-not-completed rate-limit shell blocks the green even beside a verdict" 1 "NONE did-not-run" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "No findings." "<details>" \
    "<summary>⚠️ Action not completed</summary>" "" "Review rate limited." "</details>")")"
expect "service shell heading blocks the green" 1 "NONE did-not-run" \
  "$(payload "$(reply "## Review failed" "I reviewed \`${head}\`." "" "No findings.")")"
expect "a P1 heading elsewhere is a finding, not a green" 1 "FINDINGS 1" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "### P1: Do not accept non-literal conditions" "" "No findings.")")"
expect "a bold P2 marker is a finding, not a green" 1 "FINDINGS 1" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "**P2 — stale cache key**" "" "I found no blocking issues.")")"
expect "each severity-tagged finding counts once" 1 "FINDINGS 2" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "**P1 — unchecked exit status**" "" "### P2: stale cache key")")"
expect "a finding outranks a rate-limit marker beside it" 1 "FINDINGS 1" \
  "$(payload "$(reply "**P1 — fail-open parse**" "$rate_limit")")"
expect "a severity token inside a code fence is not a finding" 1 "NONE no-verdict" \
  "$(payload "$(reply "I reviewed \`${head}\`." '```' "**P1 — example**" '```')")"
expect "a qualified verdict is not finding-free" 1 "NONE no-verdict" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found no issues except one.")")"
expect "a verdict with a trailing clause is not standalone" 1 "NONE no-verdict" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found no actionable issues, but see below.")")"
expect "a verdict inside a code fence does not count" 1 "NONE no-verdict" \
  "$(payload "$(reply "I reviewed \`${head}\`." '```' 'No findings.' '```')")"
expect "a verdict inside the analysis chain does not count" 1 "NONE no-verdict" \
  "$(payload "$(reply "I reviewed \`${head}\`." '<details>' \
    '<summary>🧩 Analysis chain</summary>' '' 'No findings.' '</details>')")"
expect "a quoted verdict does not count" 1 "NONE no-verdict" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "> No findings.")")"
expect "a sha only inside the analysis chain does not bind" 1 "NONE no-sha" \
  "$(payload "$(reply '<details>' "git rev-parse \`${head}\`" '</details>' '' 'No findings.')")"
expect "the FIRST sha by POSITION binds: a bare reviewed sha before a comparison sha in backticks" 1 "NONE other-head" \
  "$(payload "$(reply "I reviewed ${other} against \`${head:0:8}\`." "" "No findings.")")"
expect "a chat reply that only names the head is not a review" 1 "NONE not-a-review" \
  "$(payload "$(reply "At head \`${head:0:8}\`." "" "No findings.")")"
expect "a negated review claim is not a review" 1 "NONE not-a-review" \
  "$(payload "$(reply "I could not review \`${head}\` yet." "" "No findings.")")"
expect "a deferred review claim is not a review" 1 "NONE not-a-review" \
  "$(payload "$(reply "I will review \`${head}\` next." "" "No findings.")")"
expect "a six-character prefix is too short to be a sha" 1 "NONE no-sha" \
  "$(payload "$(reply "I reviewed \`${head:0:6}\`." "" "No findings.")")"
expect "a bare 40-character sha binds" 0 GREEN \
  "$(payload "$(reply "I reviewed ${head}." "" "No findings.")")"

# --- A reply that STATES findings exist (monorepo#3292) ----------------------------------------
# platform#3732: `Review complete for <sha>. I found one blocking issue.` followed by a plain
# bullet — no severity tag, no `Actionable comments posted:` marker. It read as "no verdict", which
# a caller records as "no review" while a real finding sits in the comment.
h3732f="910543e794a63eac935ec2397ce2166c70f0baa5"
h3732g="7db24990896de60d39d6adbf8719f47b96e59d08"
f3732="$(fixture finding-claim-3732.txt "249814632 3118")"
g3732="$(fixture full-review-complete-3732.txt "1308951826 5182")"
expect "platform#3732 'I found one blocking issue.' is a finding" 1 "FINDINGS 1" "$(payload "${f3732}" "${h3732f}")"
expect "platform#3732 'Full review complete for <sha>' + 'I found no new issues.'" 0 GREEN \
  "$(payload "${g3732}" "${h3732g}")"
expect "a counted claim in words" 1 "FINDINGS 2" \
  "$(payload "$(reply "Review complete for \`${head}\`." "" "I found two blocking issues:" "" "- first" "- second")")"
expect "a counted claim in digits" 1 "FINDINGS 3" \
  "$(payload "$(reply "I reviewed \`${head}\`. I found 3 new findings.")")"
expect "a claim with a trailing clause is still a finding" 1 "FINDINGS 1" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found one issue, which may already be fixed.")")"
expect "a claim outranks a later finding-free verdict" 1 "FINDINGS 1" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found an issue in the retry path." "" "No new findings.")")"
expect "a claim outranks a rate-limit marker beside it" 1 "FINDINGS 1" \
  "$(payload "$(reply "I found one blocking issue." "$rate_limit")")"
expect "the larger of the tagged and the claimed count is reported" 1 "FINDINGS 2" \
  "$(payload "$(reply "I reviewed \`${head}\`. I found two issues." "" "**P1 — unchecked exit status**")")"
expect "a quoted claim does not count" 0 GREEN \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "> I found one blocking issue." "" "No new findings.")")"
expect "a claim inside a code fence does not count" 0 GREEN \
  "$(payload "$(reply "I reviewed \`${head}\`." '```' "I found one blocking issue." '```' "No findings.")")"
expect "a claim inside the analysis chain does not count" 0 GREEN \
  "$(payload "$(reply "I reviewed \`${head}\`." '<details>' \
    "I found one blocking issue." '</details>' "No findings.")")"
expect "'I found no …' is never a claim" 0 GREEN \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found no new issues.")")"
expect "a claim about something other than issues is not a finding" 1 "NONE no-verdict" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found one helper that covers this.")")"

# The claim may follow a mention, a bullet or a dash, and may name a bug rather than an issue.
for claim in \
  "\`@devantler\` I found one blocking issue in \`x.sh\`." \
  "- I found one blocking issue." \
  "Review complete — I found one blocking issue." \
  "I've found one issue." \
  "I found the following issue:" \
  "I found another issue." \
  "I found one bug."; do
  expect "claim shape: ${claim}" 1 "FINDINGS 1" \
    "$(payload "$(reply "I reviewed \`${head}\`." "" "${claim}" "" "No new findings.")")"
done
expect "a summary claim and its per-item lines are one count, not a sum" 1 "FINDINGS 2" \
  "$(payload "$(reply "I reviewed \`${head}\`. I found two issues." "" \
    "I found one issue in a.sh." "" "I found one issue in b.sh.")")"
expect "an oversized number is one finding, never a float" 1 "FINDINGS 1" \
  "$(payload "$(reply "I reviewed \`${head}\`. I found 99999999999999999999 issues.")")"
expect "a claim about an earlier finding errs towards a finding" 1 "FINDINGS 1" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found one earlier issue is now fixed." "" "No new findings.")")"
expect "'I found the …' without 'following' is not a claim" 0 GREEN \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found the earlier findings addressed." "" "No new findings.")")"

# No exemption for benign compounds (`a regression test`, `a bug fix`): once punctuation is gone
# `one bug — fix below` and `a regression: tests fail` look the same, and those are findings.
for claim in \
  "I found a regression test covering the new path." \
  "I found a bug fix for the retry path and it is correct." \
  "I found many improvements and no problems." \
  "I found one issue; fix the quoting." \
  "I found one bug — fix below." \
  "I found a regression: tests no longer cover X."; do
  expect "errs towards a finding: ${claim}" 1 "FINDINGS 1" \
    "$(payload "$(reply "I reviewed \`${head}\`." "" "${claim}" "" "No new findings.")")"
done
expect "claim shape: I found these issues:" 1 "FINDINGS 1" \
  "$(payload "$(reply "I reviewed \`${head}\`." "" "I found these issues:" "" "No new findings.")")"

# --- Input contract ----------------------------------------------------------------------------
expect "abbreviated head is refused" 2 "" "$(payload "$(reply 'No findings.')" "${head:0:12}")"
expect "unknown key is refused" 2 "" '{"head":"'"${head}"'","author":"coderabbitai[bot]","body":"x","commit_id":"y"}'
checks=$((checks + 1))
set +e
bash "${tool}" --head "${head}" </dev/null >/dev/null 2>&1
rc=$?
set -e
if [ "${rc}" = 2 ]; then echo "ok   usage error exits 2"; else
  echo "FAIL usage error: want rc=2, got ${rc}" >&2
  failures=$((failures + 1))
fi

completed=1
echo "${checks} checks, ${failures} failures"
[ "${failures}" -eq 0 ]
