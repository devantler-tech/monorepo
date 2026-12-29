#!/usr/bin/env bash
# test-inputs: .claude/agents/daily-maintainer.md .claude/agents/portfolio-surveyor.md
# test-inputs: .claude/guides/** .claude/plugin-consumption/agentic-engineering-surveyor-diff.md
# test-inputs: .claude/scripts/coderabbit-comment-verdict.sh
# test-inputs: .claude/scripts/coderabbit-comment-verdict.test.sh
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
# test-inputs: .claude/scripts/review-request-comment.sh .claude/scripts/review-request-comment.test.sh
# test-inputs: .claude/scripts/run-affected-tests.sh
# test-inputs: .claude/skills/portfolio-maintenance/SKILL.md .github/workflows/ci.yaml AGENTS.md
#
# Guards the external-review loop (maintainer direction 2026-07-22): request the three providers in
# priority order, exactly one at a time, and stop as soon as one produces a successful current-head
# review. Findings restart the sequence after the fix; an acknowledged request stays in flight.

set -euo pipefail

# One handler stays installed through both temporary-file phases, so an abort
# cannot become a clean pass after cleanup (monorepo#3414).
section_fixture=""
constitution=""
review_loop_test_finished=0
cleanup() {
  local rc=$?
  [ -z "${section_fixture}" ] || rm -f "${section_fixture}"
  [ -z "${constitution}" ] || rm -f "${constitution}"
  if [ "${review_loop_test_finished}" != 1 ] && [ "${rc}" -eq 0 ]; then
    echo "review-provider loop contract: aborted before finishing" >&2
    rc=1
  fi
  exit "${rc}"
}
trap cleanup EXIT

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
maintenance_skill="${repo_root}/.claude/skills/portfolio-maintenance/SKILL.md"
surveyor="${repo_root}/.claude/agents/portfolio-surveyor.md"
parity_checklist="${repo_root}/.claude/plugin-consumption/agentic-engineering-surveyor-diff.md"

fail() {
  echo "review-provider loop contract: FAIL — $*" >&2
  exit 1
}

# Prose in these files is hard-wrapped, so a line-based grep cannot see a phrase that straddles a
# wrap — and a reflow would silently disarm the assertion (the wrap evasion recorded on #2566, here
# in the false-failure direction). Match against a whitespace-normalised stream so the guard tracks
# the words, not the column at which someone happened to break the line.
assert_prose() {
  local file="$1" phrase="$2" message="$3"
  grep -Fq -- "${phrase}" < <(tr '\n' ' ' <"${file}" | tr -s '[:space:]' ' ') ||
    fail "${message}"
}

# The mirror of assert_prose. A presence-only suite cannot see a RETIRED claim that survived, so a
# correction reads as applied while the wrong text still stands (monorepo#2733). `if` is required:
# a bare `grep -q … && fail` returns 1 on the PASSING path, and `set -e` would abort the run there.
assert_absent() {
  local file="$1" phrase="$2" message="$3"
  if grep -Fq -- "${phrase}" < <(tr '\n' ' ' <"${file}" | tr -s '[:space:]' ' '); then
    fail "${message}"
  fi
}

# Some review-loop rules repeat the same vocabulary in distinct phases. Assert inside the operative
# phase so a correct explanation elsewhere cannot mask a contradictory instruction where the action
# is actually chosen.
assert_section_prose() {
  local file="$1" start="$2" end="$3" phrase="$4" message="$5"
  local section
  if ! section="$(awk -v start="${start}" -v end="${end}" '
    index($0, start) { in_section = 1; found_start = 1 }
    in_section { print }
    in_section && index($0, end) { found_end = 1; exit }
    END { if (!found_start || !found_end) exit 2 }
  ' "${file}")"; then
    fail "${message} (section delimiter missing)"
  fi
  flattened="$(printf '%s\n' "${section}" | tr '\n' ' ' | tr -s '[:space:]' ' ')"
  grep -Fq -- "${phrase}" <<<"${flattened}" ||
    fail "${message}"
}

# Prove the section helper fails closed at its boundary. Without the end marker the old helper
# scanned to EOF, so matching vocabulary in a later section could satisfy an operative-phase guard.
section_fixture="$(mktemp)"
printf '%s\n' 'OPERATIVE START' 'unrelated line' 'required phrase outside the missing boundary' >"${section_fixture}"
if (assert_section_prose "${section_fixture}" 'OPERATIVE START' 'OPERATIVE END' \
  'required phrase' 'fixture delimiter missing') 2>/dev/null; then
  fail "assert_section_prose accepted a phrase after a missing end delimiter"
fi
rm -f "${section_fixture}"

# The contract is AGENTS.md plus every guide it indexes; the assertions below span several guides.
# The same cleanup handler covers this file and the earlier section fixture.
constitution="$(mktemp)"
"${repo_root}/.claude/scripts/contract-text.sh" >"${constitution}" ||
  fail "cannot assemble the agent contract"

grep -Fq 'CodeRabbit > Codex > Cursor Bugbot' "${constitution}" ||
  fail "constitution does not preserve the provider order"
# Maintainer direction 2026-12-08, withdrawing his answer on monorepo#5347: CodeRabbit is used only
# where it is free (a public repository, a PR a user account opened), and no lane asks him to pay for
# seats or a plan. The lane order above stays; the walk starts at Codex where CodeRabbit is not free.
assert_prose "${constitution}" 'Use CodeRabbit only where it is free** (maintainer direction 2026-12-08' \
  "the contract does not limit CodeRabbit to where it is free"
assert_prose "${constitution}" '**CodeRabbit where it is not free** — a private repository, or a PR a bot or GitHub App opened' \
  "the local review round does not count CodeRabbit as not delivering where it is not free"
assert_prose "${constitution}" 'On a private repository CodeRabbit Free posts a PR summary only, never a review' \
  "the contract does not exclude private repositories from CodeRabbit requests"
assert_prose "${constitution}" "CodeRabbit skips every PR whose author has \`is_bot: true\`" \
  "the contract does not exclude bot-authored PRs from CodeRabbit requests"
assert_prose "${constitution}" 'post no CodeRabbit request and start the walk at Codex' \
  "the contract does not say where the walk starts when CodeRabbit is not free"
assert_prose "${constitution}" 'Never ask the maintainer to assign a CodeRabbit seat, upgrade the plan or turn on usage-based reviews' \
  "the contract does not forbid asking for CodeRabbit spend"
# Codex answers a request only when a user account posts it (monorepo#5384): 0 of 19 App-posted
# requests drew any reply from 5 to 12 December 2026. The approved scheduled user-account route
# lets kagent request review while Botantler retains normal PR operations (monorepo#5418).
assert_prose "${constitution}" 'Codex answers only a request a user account posts** (monorepo#5384)' \
  "the contract does not say which identities Codex answers"
assert_prose "${constitution}" 'Kagent keeps Botantler for normal PR operations and posts eligible Codex requests through the approved scheduled user-account route' \
  "the contract does not bind scheduled Codex requests to the approved account"
assert_prose "${constitution}" 'request independent review for every open devantler-tech pull request that needs one, whoever opened it' \
  "the contract limits scheduled review requests to the lane's own pull requests"
assert_prose "${constitution}" 'This retires the host sweep in monorepo#5387' \
  "the contract does not retire the host review sweep after scheduled acceptance"
assert_prose "${constitution}" 'An App'"'""s Codex request marker or \`codex:no-gate\` record is never a live request or a completed Codex step at that head" \
  "the contract lets an unanswered App request stand for Codex at the head"
assert_prose "${constitution}" '**Codex for a request only a GitHub App can post**' \
  "the local review round does not count Codex as not delivering for an App's request"
# The surveyor reports the same state the guide reasons about. If it still counts an App's Codex
# marker as pending, or its expiry as a completed Codex step, an engineer reads the digest and skips
# the one Codex request that would be answered, while a later user request must stay visible.
assert_prose "${surveyor}" "a \`provider=codex\` request marker whose author""'""s REST login ends in \`[bot]\`, and a \`codex\` no-gate record whose \`request=\` names such a comment, count toward neither \`review_pending\` nor \`review_progress\`" \
  "the surveyor still counts an App-posted Codex request as pending or as a completed Codex step"
assert_prose "${surveyor}" 'a later user-account Codex request at that head is pending as usual' \
  "the surveyor's App-request filter could also hide a user-account Codex request at the same head"
grep -Fq 'Stop on the first successful current-head review' "${constitution}" ||
  fail "constitution does not stop the loop after one provider succeeds"
grep -Fq 'never request a second provider after the first success' "${constitution}" ||
  fail "constitution permits redundant reviews after the gate is already satisfied"
grep -Fq 'A provider reaction emoji on the trigger is positive in-flight evidence' "${constitution}" ||
  fail "constitution does not distinguish an acknowledged request from a silent trigger"
# A CodeRabbit chat reply means no review ran (#2818): without the rule, a run waits out the
# acknowledged-request window on it, or reads its verdict-like prose as a review result. Scoped to
# the request discipline, where the next request is actually chosen.
chat_start='## Requesting reviews — lane order and request discipline'
chat_end='**Findings restart the loop; service failures advance it.**'
assert_section_prose "${constitution}" "${chat_start}" "${chat_end}" \
  'A CodeRabbit CHAT reply to a review trigger is a trigger-parse failure' \
  "the request discipline does not classify a CodeRabbit chat reply as a trigger-parse failure"
assert_section_prose "${constitution}" "${chat_start}" "${chat_end}" \
  'the first chat reply at a head → repost once immediately in the composed shape' \
  "the request discipline does not require one immediate composed repost after the first chat reply"
assert_section_prose "${constitution}" "${chat_start}" "${chat_end}" \
  "record \`cr:no-gate@<sha>\` with \`reason=service-failure\` and advance to Codex" \
  "the request discipline gives a repeated CodeRabbit chat reply no bounded, surveyor-readable exit"
assert_section_prose "${constitution}" "${chat_start}" "${chat_end}" \
  "first** \`coderabbitai[bot]\` reply after that request" \
  "the request discipline does not bind a chat reply to the request that drew it"
assert_section_prose "${constitution}" "${chat_start}" "${chat_end}" \
  "is the per-PR \`CR-DECLINED\` refusal instead" \
  "the request discipline lets a declined chat reply be reposted as a parse failure"
assert_section_prose "${constitution}" "${chat_start}" "${chat_end}" \
  'The count starts again whenever findings restart the loop at CodeRabbit' \
  "the request discipline carries a chat-reply count across CodeRabbit rounds"
grep -Fq 'fix or refute every reported issue, then restart at CodeRabbit' "${constitution}" ||
  fail "constitution does not restart the ordered loop after review findings"
grep -Fq 'A refutation that changes no file restarts at the same head; never create an empty commit' "${constitution}" ||
  fail "constitution forces a meaningless push before restarting after a refuted finding"
grep -Fq 'A reaction earns a generous bounded wait, not an infinite lease' "${constitution}" ||
  fail "an acknowledged provider can stall the review loop forever"
grep -Fq 'body_findings=0-resolved@<sha>' "${surveyor}" ||
  fail "surveyor cannot clear a same-head CodeRabbit body finding after a recorded refutation"
grep -Fq "\`body_findings=0-resolved@<sha>\` counts as zero for CodeRabbit success" "${surveyor}" ||
  fail "a resolved repeated CodeRabbit finding can trap the provider loop"
grep -Fq 'same-SHA Codex clean supersedes findings only after all finding threads are resolved and a later re-request produces the clean marker' "${surveyor}" ||
  fail "a successful same-head Codex retry cannot terminate the loop"
grep -Fq 'same-SHA Bugbot success supersedes findings only after all finding threads are resolved and a later authenticated re-request produces that check' "${surveyor}" ||
  fail "Bugbot retries have no deterministic same-head supersession rule"
grep -Fq 'A later successful provider in the authenticated restarted sequence clears those resolved findings' "${surveyor}" ||
  fail "a successful restarted provider cannot clear resolved findings from another lane"
grep -Fq "author exactly \`devantler\` and carry the structural disclosure prefix" "${constitution}" ||
  fail "an external account can spoof a same-head body-finding resolution record"
grep -Fq 'An identical repeated same-SHA CodeRabbit finding preserves its authenticated resolution record' "${constitution}" ||
  fail "an unchanged CodeRabbit false positive can reopen forever"
grep -Fq 'Immediately before every provider request, re-read the repository-visible current-head request' "${constitution}" ||
  fail "overlapping instances can open concurrent provider lanes"
grep -Fq 'review_pending=<cr@<sha>|codex@<sha>|bugbot@<sha>|none>' "${surveyor}" ||
  fail "surveyor does not expose an in-flight provider request to sibling instances"
grep -Fq 'A request marker is authoritative only from a registered author with the structural disclosure' "${constitution}" ||
  fail "an external comment can spoof an in-flight provider request"
assert_prose "${constitution}" "The registered authors are the exact \`rest\` logins under \`authors\` and \`furtherAuthors\` of every instance in the [instance registry](../plugin-consumption/agent-instances.json)" \
  "the marker rule names no single source of registered authors"
assert_prose "${constitution}" 'When the registry cannot be read whole, no marker is authenticated and the answer is UNKNOWN' \
  "an unreadable registry could authenticate a marker"
assert_prose "${surveyor}" "Accept a marker only from an exact author registered in \`.claude/plugin-consumption/agent-instances.json\`" \
  "the surveyor accepts markers from another set of authors than the readers do"
assert_prose "${maintenance_skill}" 'accept markers only from an exact author registered in the instance registry with the structural agent disclosure' \
  "the run loop accepts markers from another set of authors than the readers do"
grep -Fq 'Only one provider request may be active at a time' "${constitution}" ||
  fail "constitution does not forbid concurrent provider requests"
# The two-phase reservation was retired on measurement 2026-07-25: it posted a blank-rendering
# comment 1-2s before its own trigger (too narrow to be observable by a sibling) and closed zero
# races across 75 elections, at a cost of 90 blank comments/7d and a doubled write rate. These
# guards keep the replacement in force and stop the retired phase returning silently.
grep -Fq 'Never post a separate pre-trigger reservation comment' "${constitution}" ||
  fail "the measured-useless two-phase reservation can silently return"
grep -Fq 'Put the request marker in the same' "${constitution}" ||
  fail "the request marker can drift back out of the trigger comment"
grep -Fq 'There is no pre-trigger reservation surface to scan' "${surveyor}" ||
  fail "surveyor can resurrect a reservation surface from stray legacy markers"
! grep -Fq 'review_reservation=' "${surveyor}" ||
  fail "surveyor still reports a retired reservation field"
assert_prose "${surveyor}" "pair it with the next exact-author comment whose first nonblank line names \`@cursor review\`" \
  'Cursor request accounting can lose a first-line trigger with a connector footer'
for pairing_definition in "${surveyor}" "${maintenance_skill}" "${constitution}"; do
  assert_prose "${pairing_definition}" 'command below a disclosure line neither pairs nor closes' \
    'a below-disclosure command can consume an authenticated pending marker'
  assert_absent "${pairing_definition}" 'next exact-author bare' \
    'bare-only pairing contradicts the actual first-line request boundary'
done
grep -Fq 'review_progress=<cr:no-gate@<sha>|codex:no-gate@<sha>|bugbot:no-gate@<sha>|none>' "${surveyor}" ||
  fail "a completed provider outcome without a green artifact is not durable across runs"
grep -Fq 'review-progress-head: <full sha> provider=<lane> outcome=no-gate' "${surveyor}" ||
  fail "silent provider expiry cannot persist progression across runs"
grep -Fq "\`review_progress\` is the furthest completed lane by provider order, never the latest artifact by time" "${surveyor}" ||
  fail "a delayed provider response can move review progression backward"
grep -Fq 'CodeRabbit is first and foremost a review provider' "${constitution}" ||
  fail "constitution still treats CodeRabbit primarily as a pre-merge evaluator"
grep -Fq "a finding-free current-head CodeRabbit review completion is \`cr@<sha>\` even without \`APPROVED\`" "${constitution}" ||
  fail "a successful CodeRabbit review still cannot satisfy the review gate"
grep -Fq 'auto-generated summary comment' "${surveyor}" ||
  fail "CodeRabbit success has no recognizable substantive completion artifact"
# The protection is that an acknowledgement is not a review — not that a whole comment type is
# discarded. The verdict-bearing form of that same type is the third satisfier pinned below.
assert_prose "${surveyor}" 'is an acknowledgement and never a review' \
  "CodeRabbit acknowledgement can be mistaken for a successful review"
grep -Fq "review object \`submitted_at\` must be later than the latest authenticated CodeRabbit request marker" "${surveyor}" ||
  fail "an old same-head CodeRabbit review can satisfy a later retry"
grep -Fq 'Missing or delayed pre-merge output never blocks promotion' "${constitution}" ||
  fail "absent ancillary CodeRabbit output can still block a reviewed PR"
grep -Fq "fold it into \`body_findings\`" "${surveyor}" ||
  fail "an explicit CodeRabbit pre-merge problem is not preserved as a review finding"

# With `reviews.fail_commit_status: false`, the `CodeRabbit` commit status carries `state: success`
# for three different outcomes — a completed review, a review that never ran because auto-review is
# disabled, and a rate-limited refusal (monorepo#2676). Auto-review is disabled portfolio-wide, so
# the skipped form is the DEFAULT state
# of every head: a green keyed on the state alone marks every never-reviewed PR as reviewed. These
# guards keep the `description` discriminator, and the status's corroborator-not-satisfier role, in
# all three overlays that describe the swept surfaces.
assert_prose "${constitution}" 'Review skipped: automatic reviews are disabled' \
  "constitution does not name the not-run CodeRabbit status description"
assert_prose "${constitution}" "the \`description\` is the only discriminator" \
  "constitution does not make the status description the discriminator"

# Read edited quota evidence; a read never extends the provider's timer.
assert_prose "${constitution}" 'Read CodeRabbit'"'""s edited summary by \`updated_at\`" \
  "constitution omits the edited summary quota surface"
assert_prose "${constitution}" 'bind a relative timer to its provider event rather than extending it on reads' \
  "a provider timer could restart whenever an agent reads it"
assert_prose "${constitution}" 'command replies for message limits' \
  "constitution omits CodeRabbit message-limit evidence"
assert_prose "${constitution}" 'corroborator, never a satisfier' \
  "the CodeRabbit commit status can satisfy the green-review gate on its own"
assert_absent "${constitution}" 'required corroborator' \
  "the CodeRabbit commit status is called required, although most heads never carry an informative one"
assert_absent "${surveyor}" 'required corroborator' \
  "the surveyor calls the CodeRabbit commit status required"
assert_prose "${surveyor}" 'Review skipped: automatic reviews are disabled' \
  "surveyor lost the not-run CodeRabbit status marker"
assert_prose "${surveyor}" "the \`description\` is the discriminator, never the state" \
  "surveyor can read a skipped CodeRabbit review as a green"
assert_prose "${maintenance_skill}" 'Review skipped: automatic reviews are disabled' \
  "portfolio-maintenance is blind to the not-run CodeRabbit status"
# The parity checklist gates deletion of the local surveyor overlay, so a deployment-hardened rule
# absent from it is one the overlay removal drops silently.
assert_prose "${parity_checklist}" 'CodeRabbit commit-status description discriminator' \
  "removing the surveyor overlay would silently drop the status discriminator"

# 🔴 The status is TRANSIENT and, where auto-review is disabled, PERMANENTLY UNINFORMATIVE — so it
# cannot be a required conjunct (monorepo#3015). Measured 2026-08-24:
#   * platform#3311 @ cd7f1c00eb — CodeRabbit posted 2 real findings; description
#     `Review skipped: automatic reviews are disabled`. A head CodeRabbit certainly reviewed is the
#     control, so the description cannot evidence whether an on-demand review ran.
#   * platform#3311 @ a2ada72723 — finding-free verdict; same description, `updated_at` 23:13:31Z
#     POSTDATING the 23:08:53Z request, so freshness is not the discriminator either.
#   * ksail / actions — NO CodeRabbit status at all (unfiltered controls: 0 commit statuses, and
#     43 check-runs on the ksail head with no CodeRabbit check). Absence is a fourth state.
#   * platform#3344 @ e94216b3 — CodeRabbit replied `Review rate limited` at 20:49:29Z (still
#     readable in the comment today); the status at that head now reads the disabled default,
#     `updated_at` 21:06:55Z. The status LOST the refusal.
# Requiring `Review completed` therefore fails CLOSED on every real review here, and reading the
# status later fails OPEN on a refusal. Both directions are guarded below.
assert_absent "${constitution}" 'is a not-run marker in the same family as a rate-limit marker' \
  "constitution still classes the auto-review-disabled default as a not-run marker (#3015)"
assert_prose "${constitution}" 'uninformative status' \
  "constitution does not name the uninformative-status class that must not defeat a green (#3015)"
assert_prose "${constitution}" 'no status at all' \
  "constitution does not treat an ABSENT CodeRabbit status as uninformative (#3015)"
assert_prose "${constitution}" 'durable record of a refusal is the reply comment body' \
  "constitution does not move refusal detection onto the durable reply body (#3015)"
assert_absent "${surveyor}" "or \`Review rate limited\` when none did" \
  "surveyor still claims the skipped description evidences that no review ran (#3015)"
assert_absent "${surveyor}" "fails closed to \`none\`" \
  "surveyor still fails an absent CodeRabbit status closed to none (#3015)"
assert_prose "${surveyor}" 'uninformative status' \
  "surveyor lost the uninformative-status class (#3015)"
assert_absent "${surveyor}" "**And** the head must also carry a CodeRabbit commit status whose \`description\` begins \`Review completed\`" \
  "surveyor still makes the transient Review-completed status a required green-review conjunct (#3015)"
assert_prose "${maintenance_skill}" 'uninformative status' \
  "portfolio-maintenance lost the uninformative-status class (#3015)"
assert_prose "${parity_checklist}" 'uninformative status' \
  "removing the surveyor overlay would silently drop the uninformative-status split (#3015)"
# 🔴 DIRECTION, not vocabulary. The assertions above are presence checks, so on their own they would
# still pass if a document named the uninformative class and then said it defeats a green. These bind
# the EFFECT of each class, in both directions, so the loosening and the protection are asserted
# together and neither can be dropped alone (CodeRabbit, #3016).
assert_prose "${constitution}" 'must NOT defeat the green' \
  "constitution names the uninformative class but never states that it must not defeat a green"
assert_prose "${constitution}" 'defeats the green' \
  "constitution no longer states that an explicit not-run marker DEFEATS a green — the protection was dropped with the loosening"
for direction_file in "${surveyor}" "${maintenance_skill}" "${parity_checklist}"; do
  assert_prose "${direction_file}" 'defeats the green' \
    "${direction_file} lost the statement that a not-run marker defeats a green"
done
# 🔴 BOTH directions, in EVERY consumer — not the loosening in one document and the protection in the
# rest. Asserting `must NOT defeat` only on the constitution leaves the other three bound solely by
# `defeats the green`, which describes the not-run case; a regression that makes an UNINFORMATIVE
# status defeat a green therefore passes this suite, and the surveyor is the document that actually
# emits `green_review`. That regression is the original defect restored — `green_review=none` over
# real CodeRabbit reviews, then weekly-limited Codex and monthly-limited Bugbot spent on an
# already-reviewed head (CodeRabbit, #3016). The phrase is `must NOT defeat` rather than the
# constitution's longer `must NOT defeat the green` because all three consumers write it as
# "an **uninformative status** that must NOT defeat it".
for uninformative_direction_file in "${surveyor}" "${maintenance_skill}" "${parity_checklist}"; do
  assert_prose "${uninformative_direction_file}" 'must NOT defeat' \
    "${uninformative_direction_file} names the uninformative class but never states that it must not defeat a green — the loosening was dropped while the protection stayed"
done
# The transient STATUS must be bound to THIS request, or a spent refusal from an earlier round vetoes
# a genuine later green — the fail-closed this change would otherwise re-introduce one round later.
# Scope matters: this recency test is correct for the status and WRONG for the durable reply (below).
for staleness_file in "${constitution}" "${surveyor}" "${parity_checklist}"; do
  assert_prose "${staleness_file}" 'at least as new as the' \
    "${staleness_file} does not bind the status not-run marker to the artifact's recency, so a spent refusal still vetoes a green"
done
# ...and that recency test must stay pinned to the STATUS field it compares. Left unscoped it reads as
# a general rule and migrates onto the durable reply, where it is a fail-open (see the round binding
# immediately below) — which is exactly how it reached the maintenance skill.
for status_scoped_file in "${constitution}" "${surveyor}" "${parity_checklist}"; do
  assert_prose "${status_scoped_file}" "status \`updated_at\`" \
    "${status_scoped_file} does not tie the artifact-recency test to the status updated_at, so it can migrate onto the durable reply"
done
# The DURABLE REPLY is bound by ROUND, never by artifact recency. A refusal is what CAUSES the
# auto-generated summary to refresh — measured 3 s on monorepo#3016 and 4 s on platform#3344 — so the
# summary is ALWAYS newer than the refusal and an artifact-timestamp test can never let the refusal
# win. Applied to the reply it therefore re-accepts the refreshed summary as a green with no review
# behind it: the exact fail-open #3015 exists to close, reintroduced by the fix for it.
assert_prose "${maintenance_skill}" 'defeats the green **whatever the summary says**' \
  "the maintenance skill lets the refreshed summary outrank the refusal that refreshed it"
assert_prose "${maintenance_skill}" 'Bind it to this request by its ROUND' \
  "the maintenance skill does not bind the durable refusal by round, so it has no spent-refusal protection"
# ...and this binding must hold on EVERY surface that reads the refusal, not just the run procedure.
# Newest-at-this-head does not identify a round: a head carries several request rounds, so an earlier
# round's refusal can still be the newest reply and would veto a genuine later green (fail-closed).
for round_bound_file in "${constitution}" "${maintenance_skill}" "${surveyor}" "${parity_checklist}"; do
  assert_prose "${round_bound_file}" 'postdates the newest authenticated' \
    "${round_bound_file} does not key the durable refusal on the request marker, so its round test is unfalsifiable"
done
# NEGATIVE CONTROL for the reintroduction path: the reply-scoped artifact-recency wording must stay
# GONE from the maintenance skill, not merely be supplemented by the round binding.
assert_absent "${maintenance_skill}" 'defeats a green only while it is at least as new as the satisfying artifact' \
  "the reply-scoped artifact-recency test is back in the maintenance skill, re-opening the summary fail-open"
# The refusal read must be scoped to a positively identified command-invocation reply. An unscoped
# "durable bot comment" match is a blocklist over arbitrary prose: any coderabbitai[bot] body that
# mentions a limit would veto a real green.
for scoped_file in "${constitution}" "${surveyor}" "${maintenance_skill}"; do
  assert_prose "${scoped_file}" 'newest same-head command-invocation reply' \
    "${scoped_file} does not scope the refusal read to a positively identified command reply"
done
# And the surveyor must still emit the refusal OUTCOME, not merely describe the input.
assert_prose "${surveyor}" 'green_review=none' \
  "surveyor no longer names the green_review=none outcome, so the refusal path has no asserted result"
# NEGATIVE CONTROL, kept as prose so it cannot be quietly dropped: a rate-limited head must still
# report `green_review=none`, and the check that proves it must read the durable reply body — a
# status-based control passes vacuously once the status has reverted to the default.
assert_prose "${constitution}" 'a rate-limit, quota, or service marker saying the review did not run is never a green whatever its shape' \
  "constitution lost the artifact-level refusal rejection that the durable control depends on"
# ...and that rejection is asymmetric (monorepo#2764): it blocks the green, never the findings the
# same artifact carries. Dropping this lets a rate-limited P2 read as zero findings, advance the
# lane, and merge on the next provider's green with the finding unaddressed.
assert_prose "${constitution}" 'it never discards a finding the same artifact carries' \
  "constitution lets a did-not-run marker discard a finding the same artifact carries"
assert_prose "${maintenance_skill}" 'any finding it carries still counts as a non-thread review finding' \
  "maintenance skill lets a did-not-run marker discard a finding the same artifact carries"
assert_prose "${surveyor}" 'yet any finding in it still counts' \
  "surveyor lets a did-not-run marker discard a finding the same artifact carries"
for contract_file in "${constitution}" "${surveyor}" "${maintenance_skill}"; do
  if grep -Fq 'premerge=' "${contract_file}"; then
    fail "standalone CodeRabbit pre-merge readiness state remains in ${contract_file}"
  fi
done

# monorepo#2620 established that an EMPTY CodeRabbit review object is a reply container, not a review.
# Its fix (#2677) landed only in the surveyor overlay, leaving the contract — the surface every lane
# reads, and the normative statement of the gate — accepting a bare `commit_id == head` match.
# Measured over the 60 most recently merged monorepo PRs (2026-08-07): 16 of 19 CodeRabbit review
# objects sitting at a merged head were empty, and monorepo#2607 and #2658 merged with an empty
# container as the ONLY head-matching artifact and no Codex or Bugbot green. The gate's own predicate
# matched a non-review, on the one control standing between an unreviewed change and main.
#
# Each assertion pins one COMPLETE operand: `assert_prose` flattens the file first, so the phrase is
# matched against the words rather than the column the prose happens to wrap at.
assert_prose "${constitution}" 'positively identified as a review' \
  "constitution accepts a CodeRabbit review object without identifying it as a review"
assert_prose "${constitution}" 'an empty object is a reply container, never a review' \
  "constitution does not reject an empty CodeRabbit reply container at head"
# The surveyor already carries the guard (#2677). Pinning it here too keeps the two surfaces from
# drifting apart again in the direction that caused this defect.
assert_prose "${surveyor}" 'Actionable comments posted:' \
  "surveyor lost the positive identification of a CodeRabbit review object"

# monorepo#2819: CodeRabbit now emits every real review body behind an agent-hint HTML comment, so a
# body that BEGINS WITH the marker no longer describes any genuine review. Measured on four
# substantive review objects (monorepo#2810 at 07:18:36Z and 10:56:58Z, monorepo#2723 on 2026-08-12
# at 20:33:20Z and 21:59:21Z) — all four carry the prefix. The identification fails CLOSED, so a real
# current-head review reads as "no review" and the run walks down into weekly-limited Codex and
# monthly-limited Bugbot: the exact inversion the cheapest-lane-first order exists to prevent.
#
# The rule is prose an agent executes, so the drift risk is a later edit quietly restoring the bare
# BEGINS-WITH test at one of the five sites. The fixture below is REAL captured output rather than a
# hand-written sample, and the OLD rule is kept as a live ablation: it must FAIL on that fixture, or
# the fixture no longer reproduces the defect this guard was filed against.
cr_hint_fixture="${repo_root}/.claude/scripts/fixtures/coderabbit-review-body-hint-prefix-2819.txt"
[ -r "${cr_hint_fixture}" ] ||
  fail "the captured CodeRabbit hint-prefixed review body fixture is missing"
# monorepo#2748: a review whose findings ALL sit outside the diff opens with the outside-diff CAUTION
# block and carries no marker anywhere. Captured whole from monorepo#2723 at 9ab847e372 so the
# marker's absence is a property of real output, not of a trimmed sample.
cr_outside_diff_fixture="${repo_root}/.claude/scripts/fixtures/coderabbit-review-body-outside-diff-2748.txt"
[ -r "${cr_outside_diff_fixture}" ] ||
  fail "the captured CodeRabbit outside-diff review body fixture is missing"

# Remove leading HTML comment blocks (and the whitespace around them), then apply the unchanged
# BEGINS-WITH test. An unterminated comment stops the strip rather than consuming the whole body.
# The iteration bound makes the loop STRUCTURALLY terminating. Without it, the unterminated-comment
# branch below is the only thing stopping an infinite repeat, so removing that branch would make this
# contract test HANG rather than fail — an unbounded loop is a worse signal than a wrong answer, and
# `timeout` is not installed on macOS, so the bound cannot be applied from outside.
strip_leading_html_comments() {
  local body="$1" rest guard=0
  while [ "${guard}" -lt 64 ]; do
    guard=$((guard + 1))
    body="${body#"${body%%[![:space:]]*}"}"
    case "${body}" in
    '<!--'*)
      rest="${body#*-->}"
      # No closing delimiter: an unterminated comment must not consume the rest of the body.
      if [ "${rest}" = "${body}" ]; then break; fi
      body="${rest}"
      ;;
    *) break ;;
    esac
  done
  printf '%s' "${body}"
}

# The fixed rule: prefix-tolerant, but still ANCHORED — never a substring search.
cr_body_identifies_as_review() {
  case "$(strip_leading_html_comments "$1")" in
  '**Actionable comments posted:'*) return 0 ;;
  '> [!CAUTION]'$'\n''> Some comments are outside the diff'*) return 0 ;;
  *) return 1 ;;
  esac
}

# The rule as it stood before #2748, kept ONLY as the ablation below.
cr_body_identifies_pre_2748() {
  case "$(strip_leading_html_comments "$1")" in
  '**Actionable comments posted:'*) return 0 ;;
  *) return 1 ;;
  esac
}

# The rule as it stood before #2819, kept ONLY as the ablation below.
cr_body_identifies_pre_2819() {
  case "$1" in
  '**Actionable comments posted:'*) return 0 ;;
  *) return 1 ;;
  esac
}

cr_hint_body="$(cat "${cr_hint_fixture}")"

# ABLATION — the defect must still reproduce on real data, or this guard proves nothing.
if cr_body_identifies_pre_2819 "${cr_hint_body}"; then
  fail "the captured fixture no longer reproduces #2819 — the pre-fix rule matched it, so this guard is vacuous"
fi
cr_body_identifies_as_review "${cr_hint_body}" ||
  fail "prefix-tolerant identification does not recognise a real hint-prefixed CodeRabbit review body"

cr_outside_diff_body="$(cat "${cr_outside_diff_fixture}")"
case "${cr_outside_diff_body}" in
*'Actionable comments posted'*)
  fail "the outside-diff fixture carries the marker, so it no longer reproduces #2748"
  ;;
esac
if cr_body_identifies_pre_2748 "${cr_outside_diff_body}"; then
  fail "the captured fixture no longer reproduces #2748 — the pre-fix rule matched it, so this guard is vacuous"
fi
cr_body_identifies_as_review "${cr_outside_diff_body}" ||
  fail "a real CodeRabbit review whose findings all sit outside the diff is not identified as a review"
# Only CodeRabbit's outside-diff block qualifies: another CAUTION, or the block further in, does not.
if cr_body_identifies_as_review "> [!CAUTION]
> Not the outside-diff block."; then
  fail "any CAUTION block is identified as a review, not only the outside-diff one"
fi
if cr_body_identifies_as_review "Some prose first.
> [!CAUTION]
> Some comments are outside the diff and can’t be posted inline."; then
  fail "the outside-diff block is matched further in rather than at the start of the stripped body"
fi

# NEGATIVE CONTROLS — the empty-container rejection (#2620/#2677) must survive the widening, and
# stripping comments must not turn arbitrary prose into a review.
if cr_body_identifies_as_review ""; then
  fail "an empty CodeRabbit reply container is identified as a review"
fi
if cr_body_identifies_as_review "<!-- coderabbit-cli-agent-hint:v3
-->"; then
  fail "a body carrying only the hint comment is identified as a review"
fi
if cr_body_identifies_as_review "> [!TIP]
> For best results, initiate chat on the files or code changes."; then
  fail "a CodeRabbit chat acknowledgement is identified as a review"
fi
# The marker must still be at the START of the stripped body — a mention further in is not a review.
if cr_body_identifies_as_review "Some prose that merely mentions **Actionable comments posted: 2**"; then
  fail "identification degraded from an anchored match to a substring search"
fi
# MULTILINE anchoring. The single-line control above displaces the marker only horizontally, so a
# LINE-anchored implementation (`grep '^\*\*Actionable'`, or a per-line loop) still passes it while
# accepting this body — the marker starts a line, just not the body. Pin the anchor to the whole
# stripped body, not to any line within it.
if cr_body_identifies_as_review "Some prose about a review.
**Actionable comments posted: 2**"; then
  fail "identification anchors per-LINE, so prose followed by the marker is accepted as a review"
fi
# A malformed body — a leading `<!--` with no `-->` — must be REJECTED rather than have its opening
# delimiter silently consume the rest. Verified 2026-08-13: deleting the early `break` leaves this
# control passing, because the iteration bound stops the loop and the body is returned unchanged, so
# it still fails the anchored match. That is stated rather than glossed — this control pins the
# REJECTION, not the break, and the bound above is what actually removes the hang risk. The break is
# an early exit, and its removal is observationally inert only while that bound stands.
if cr_body_identifies_as_review "<!-- unterminated hint
**Actionable comments posted: 2**"; then
  fail "an unterminated leading comment is consumed, so a malformed body is identified as a review"
fi

# The five prose sites that state the rule, each pinned by its OWN surrounding text.
# A bare file-wide presence check would be satisfied by any one occurrence, so the operational
# instruction — the lane table, or the surveyor's primary directive — could regress to the unstripped
# begins-with predicate while a later explanatory paragraph kept the phrase and the suite stayed
# green. Those are the occurrences a run actually executes, so each is asserted separately.
assert_prose "${constitution}" \
  "begins \`**Actionable comments posted:\` — **after stripping any leading HTML comments and the whitespace around them**, since CodeRabbit prefixes real bodies" \
  "constitution's green-review LANE TABLE lost the strip, so its operational row rejects every real review"
assert_prose "${constitution}" \
  "its body begins \`**Actionable comments posted:\` **after stripping any leading HTML comments and the whitespace around them**, because" \
  "constitution's CodeRabbit-success paragraph lost the strip, so a real review reads as none"
assert_prose "${surveyor}" \
  "\`**Actionable comments posted:\`, after stripping any leading HTML comments and the whitespace around them** — a positive" \
  "surveyor's primary cr@<sha> instruction lost the strip, so the digest reports green_review=none over a real green"
assert_prose "${surveyor}" \
  "begins \`**Actionable comments posted: N**\` **once its leading HTML comments and surrounding whitespace are stripped**" \
  "surveyor's artifact-shape rationale lost the strip, so the two surveyor sites can drift apart"
assert_prose "${parity_checklist}" \
  "begins \`**Actionable comments posted:\` **after stripping any leading HTML comments and the whitespace around them**; an empty object is a reply" \
  "surveyor parity checklist does not carry the prefix-tolerant identification"
# The widening must not become a bare commit_id match — the empty-container measurement still stands.
assert_prose "${constitution}" 'never weaken this to a bare' \
  "constitution lost the prohibition on weakening identification to a bare commit_id match"
# monorepo#2748: every site that states the rule also names the outside-diff opening.
assert_prose "${constitution}" \
  "or, when every finding sits outside the diff, the body instead begins with the outside-diff \`> [!CAUTION]\` block" \
  "constitution's green-review LANE TABLE does not identify a review that opens with the outside-diff block"
assert_prose "${constitution}" \
  "a body opening instead with the outside-diff \`> [!CAUTION]\` block is a review too" \
  "constitution's CodeRabbit-success paragraph does not identify a review that opens with the outside-diff block"
assert_prose "${constitution}" \
  "that exact two-line opening identifies a review too; any other \`CAUTION\` text does" \
  "constitution lost the anchored outside-diff identification and its narrowing to that exact block"
assert_prose "${surveyor}" \
  'which a review carries **instead of** the marker when every' \
  "surveyor's primary cr@<sha> instruction does not identify a review that opens with the outside-diff block"
assert_prose "${parity_checklist}" \
  'A body opening instead with the outside-diff' \
  "surveyor parity checklist does not carry the outside-diff identification"
assert_prose "${maintenance_skill}" \
  "\`**Actionable comments posted:\` or the outside-diff \`> [!CAUTION]\` block, never an empty container" \
  "maintenance skill does not state how a CodeRabbit review object is positively identified"
# monorepo#5360: since 2026-12 a findings review carries no marker, only a leading layout comment.
# Every site that states the rule names it, or that site reads every findings review as none. Each
# is scoped to the rule's point of use, so the text cannot move elsewhere and still pass.
assert_section_prose "${constitution}" "- **CodeRabbit** (\`coderabbitai[bot]\`)" \
  "- **Codex** (\`chatgpt-codex-connector[bot]\`)" \
  "those leading comments include \`<!-- actionable-findings-layout:v1 -->\` (monorepo#5360)" \
  "constitution's green-review LANE TABLE does not identify a findings-layout review"
assert_section_prose "${constitution}" \
  "**CodeRabbit success is about its review result, not GitHub's approval event:**" \
  '**Discriminate on substance, not on comment type:**' \
  "and so is one whose leading comments include \`<!-- actionable-findings-layout:v1 -->\`" \
  "constitution's CodeRabbit-success paragraph does not identify a findings-layout review"
assert_section_prose "${surveyor}" "Report \`cr@<sha>\` for a finding-free CodeRabbit" \
  'Judge each current-head CodeRabbit review object with the' \
  "carry \`<!-- actionable-findings-layout:v1 -->\` among those leading comments and no marker at all" \
  "surveyor's primary cr@<sha> instruction does not identify a findings-layout review"
assert_section_prose "${parity_checklist}" '4d. **CodeRabbit review-object positive identification**' \
  '4e. **CodeRabbit verdict-bearing command reply**' \
  "include \`<!-- actionable-findings-layout:v1 -->\` (monorepo#5360): it carries findings and no marker" \
  "surveyor parity checklist does not carry the findings-layout identification"
assert_section_prose "${maintenance_skill}" \
  "Fetch \`headRefOid\` while deepening every actionable PR. A finding-free CodeRabbit" \
  'bind its substantive auto-generated summary comment to the authenticated' \
  "or those comments include \`<!-- actionable-findings-layout:v1 -->\`, which always carries findings" \
  "maintenance skill does not identify a findings-layout review"

# monorepo#2758, measured on platform#3051 head 992a93caecd1: the head's status read
# `Review completed`, the newest review object was an empty container at an OLDER head, and the
# summary comment named no sha at all — so the finding-free verdict existed ONLY in the
# command-invocation reply. Rejecting that comment TYPE reported `green_review=none` over a real
# green and sent the run down into weekly-limited Codex and monthly-limited Bugbot.
#
# Both halves are pinned deliberately. The ACCEPT half alone would still pass if a later edit
# re-broadened the rule to every command reply, and the REJECT half alone would still pass if the
# third artifact were dropped again — so each surface asserts that it accepts a verdict-bearing
# reply AND that a bare acknowledgement remains a non-review.
# EVERY deployed surface that describes the CodeRabbit artifacts is in this loop, including the
# run-loop overlay a scheduled execution actually follows (monorepo#2759 review, P1): a conjunct
# present in the contract but absent from the overlay is a fail-open with the suite still green.
for f in "${constitution}" "${surveyor}" "${maintenance_skill}"; do
  assert_prose "${f}" 'command-invocation reply comment carrying a verdict' \
    "$(basename "${f}") does not accept CodeRabbit's verdict-bearing command reply, so a real green at head reads as none"
  assert_prose "${f}" 'I found no actionable issues' \
    "$(basename "${f}") does not pin the verdict line that discriminates a review from an acknowledgement"
  assert_prose "${f}" "prefix of \`headRefOid\`" \
    "$(basename "${f}") does not require the reply's sha to PREFIX-match the head, so a reply naming an older head would satisfy the gate"
  assert_prose "${f}" 'is an acknowledgement and never a review' \
    "$(basename "${f}") no longer rejects a bare Action-performed shell, so an acknowledgement carrying no verdict satisfies the gate"
  # Measured on the same corpus: platform#3051 comment 5236900950 carries the verdict phrase with NO
  # `at <sha>` clause and reviews an EARLIER head. Dropping the sha conjunct is the obvious
  # simplification and it fails OPEN, so each surface must keep saying both are required.
  assert_prose "${f}" "no \`at <sha>\` clause" \
    "$(basename "${f}") does not record that a verdict can omit the sha, so a stale review would satisfy the gate"
  # Freshness is the THIRD conjunct and the easiest to lose: without it a reply posted BEFORE the
  # request satisfies a later round at the same head. The review object and the summary already
  # carry it, so the reply must too, on every surface that describes the reply.
  assert_prose "${f}" 'updated after that request' \
    "$(basename "${f}") does not require the verdict reply to post-date the request, so a pre-request reply satisfies a later round"
  # The reply is matched on plain prose, not a structural marker, so the author bind is what stops
  # any account posting the two phrases with the head prefix and being read as a green.
  assert_prose "${f}" 'user.login == "coderabbitai[bot]"' \
    "$(basename "${f}") does not bind the CodeRabbit artifacts to the bot author, so a spoofed comment satisfies the gate"
done
assert_prose "${parity_checklist}" 'user.login == "coderabbitai[bot]"' \
  "parity checklist does not bind the artifacts to the bot author, so a plugin implementation would accept a spoofed comment"
# The overlay's superseded blanket rejection is what Codex found still contradicting the contract.
assert_absent "${maintenance_skill}" 'Never count an auto-generated command reply/acknowledgement' \
  "portfolio-maintenance again rejects every CodeRabbit command reply, contradicting the contract at runtime"
# The refute half: the superseded rule rejected the comment TYPE outright, which is exactly what
# discarded the verdict. Its return would re-open the defect while every accept assertion above
# still passed.
assert_absent "${constitution}" 'Reject auto-generated command replies/acknowledgements' \
  "constitution again rejects every CodeRabbit command reply, discarding the verdict-bearing one"
assert_absent "${surveyor}" 'Never count an auto-generated command reply, acknowledgement, quota notice, or service shell as a review completion' \
  "surveyor again rejects every CodeRabbit command reply, discarding the verdict-bearing one"
# The parity checklist gates deletion of the local surveyor overlay, so a rule absent from it is one
# the overlay removal drops silently — the same guard pattern as 4c above.
assert_prose "${parity_checklist}" 'CodeRabbit review-object positive identification' \
  "removing the surveyor overlay would silently drop the review-object identification"
# The checklist is what a plugin implementation follows once the local overlay is deleted, so its
# SUBSTANCE is pinned, not just its section title (monorepo#2759 review): a conjunct present in the
# two prose surfaces but absent here is a fail-open with every other assertion above still green.
assert_prose "${parity_checklist}" 'CodeRabbit verdict-bearing command reply' \
  "removing the surveyor overlay would silently drop the third CodeRabbit satisfier"
assert_prose "${parity_checklist}" "prefix-matching \`headRefOid\`" \
  "parity checklist does not require the reply's sha to prefix-match the head"
assert_prose "${parity_checklist}" 'I found no actionable issues' \
  "parity checklist does not require the verdict line, so an acknowledgement would satisfy a plugin implementation"
assert_prose "${parity_checklist}" 'updated after the latest authenticated' \
  "parity checklist omits request freshness, so a pre-request reply at the same head satisfies a later round"
assert_prose "${parity_checklist}" 'stays an acknowledgement' \
  "parity checklist no longer rejects a bare Action-performed shell"

# monorepo#3290, measured on ksail#6930 head a333b570d11d: `@coderabbitai full review` — the command
# this contract itself prescribes for escaping the incremental/chat-misparse wedge — announces its
# completion as `Full review is complete for <full 40-char sha>` / `I found no blocking issues`,
# which matches NONE of the three literal shapes above. On that PR CodeRabbit emitted 4 such
# completions and 7 such verdicts and ZERO in the recognised wording, so the matcher was blind to
# every verdict it produced: the run reported `green_review=none` over a real current-head green and
# then spent weekly-limited Codex and monthly-limited Bugbot, both of which returned usage limits.
# Worse, it recorded the blindness as a fact ABOUT CodeRabbit in durable memory.
#
# Pinned on every surface, and conjunctively — the completion wording ALONE would accept a
# completion naming an older head, which is the same fail-open the `at <sha>` clause closes for the
# other verdict form.
for f in "${constitution}" "${surveyor}" "${maintenance_skill}" "${parity_checklist}"; do
  assert_prose "${f}" 'Full review is complete for' \
    "$(basename "${f}") does not recognise the completion wording of \`@coderabbitai full review\`, so a real current-head green reads as none and the metered lanes are spent"
  assert_prose "${f}" 'I found no blocking issues' \
    "$(basename "${f}") does not pin \`full review\`'s verdict line, so its completion cannot be told from an acknowledgement"
  assert_prose "${f}" "must still match \`headRefOid\`" \
    "$(basename "${f}") accepts the completion wording without binding it to the head, so a completion naming an older head satisfies the gate"
  # The author bind read "all THREE artifacts" while there are now four forms, so the newest one sat
  # OUTSIDE the spoofing guard — any account could post the completion wording at the head and be read
  # as a green. Caught in self-review before this shipped. Keep the quantifier form-agnostic so a
  # fifth form cannot reopen it.
  assert_absent "${f}" 'three artifacts' \
    "$(basename "${f}") binds the author to a FIXED COUNT of artifacts, leaving the newest verdict form outside the spoofing guard"
done
# monorepo#3008: CodeRabbit words one finding-free verdict many ways, so the contract judges a reply
# comment by STRUCTURE with a helper instead of growing a phrase list that the next rewording
# escapes. The contract must route that judgement to the helper and say the wordings are examples.
assert_prose "${constitution}" 'coderabbit-comment-verdict.sh --input -' \
  "the contract does not route a CodeRabbit reply comment to the structural verdict helper, so an unlisted wording of a real green reads as none"
assert_prose "${constitution}" 'Those two wordings are examples, not the definition' \
  "the contract presents the two verdict wordings as the definition, so an unlisted wording of a real green reads as none"
if grep -Fq 'pre-merge summary parsing' "${parity_checklist}"; then
  fail "plugin-parity checklist can reintroduce the removed pre-merge gate"
fi
grep -Fq "finding-free CodeRabbit completion without requiring \`APPROVED\`" "${parity_checklist}" ||
  fail "plugin-parity checklist does not recognize CodeRabbit review completions"

# The consumer contract, surveyor overlay, and deployment run-loop overlay must remain independently
# followable without recreating the superseded multi-provider interpretation. The legacy Claude alias
# is deliberately excluded: it routes to the plugin and must not duplicate review policy.
grep -Fq 'stop on its first successful current-head review' "${maintenance_skill}" ||
  fail "portfolio-maintenance does not stop after the first provider succeeds"
grep -Fq 'one provider request at a time' "${maintenance_skill}" ||
  fail "portfolio-maintenance permits concurrent provider requests"
grep -Fq 'a successful current-head review from any one provider completes the review gate' "${surveyor}" ||
  fail "portfolio-surveyor still requires CodeRabbit output in addition to another green provider"

# Codex publishes findings in COMMENT form as well as as review objects (monorepo#2577, measured on
# monorepo#2559 head 948bb06f73): a `## Review finding` issue comment carried an open P2 while the
# clean-pass comment landed 41s later at the same head, with zero review objects and zero threads at
# that head. Every pentad item therefore read clear over a live finding. These guards keep item (c)
# covering that surface.
assert_prose "${constitution}" 'its green and its findings in comment form' \
  "constitution still claims Codex findings are only ever review objects"
assert_prose "${constitution}" "\`## Review finding\` section is a non-thread review finding" \
  "a Codex comment-form finding does not count toward the non-thread finding gate"
assert_prose "${surveyor}" "\`## Review finding\` section is a non-thread review finding" \
  "surveyor item (c) is blind to a Codex comment-form finding"
assert_prose "${surveyor}" 'full 40-character sha in its blob permalinks' \
  "surveyor has no way to attribute a Codex comment-form finding to a head"
assert_prose "${surveyor}" 'counts as CURRENT-HEAD until an authenticated disclosed resolution reply clears it' \
  "an unattributable Codex comment finding fails OPEN instead of closed"
assert_prose "${surveyor}" 'A newer Codex clean-pass comment never clears an older same-head comment finding' \
  "the 41-second ordering trap can clear an open Codex comment finding"
assert_prose "${maintenance_skill}" "\`## Review finding\` section is a non-thread review finding" \
  "portfolio-maintenance does not sweep the Codex comment-finding surface"

# Behavioural: the documented attribution mechanism must actually recover the reviewed head from a
# REAL Codex comment-form finding. Fixture is the verbatim monorepo#2559 pair, so a change in what
# Codex posts breaks this test rather than silently disarming the rule.
fixture="${repo_root}/.claude/scripts/fixtures/codex-comment-finding-2559.json"
[ -r "${fixture}" ] || fail "the monorepo#2559 Codex comment fixture is missing"
finding_body="$(jq -r '.[]|select(.body|test("^## Review finding"))|.body' "${fixture}")"
[ -n "${finding_body}" ] || fail "fixture carries no Codex comment-form finding"
green_body="$(jq -r '.[]|select(.body|test("Didn.t find any major issues"))|.body' "${fixture}")"
[ -n "${green_body}" ] || fail "fixture carries no Codex clean-pass comment"
# The defect itself: the finding comment carries NO `**Reviewed commit:**` marker, which is why the
# marker-based sweep could not see it. If that ever changes, this rule needs revisiting.
if grep -Fq '**Reviewed commit:**' <<<"${finding_body}"; then
  fail "fixture finding comment now carries a Reviewed-commit marker; re-derive the attribution rule"
fi
expected_head='948bb06f73809c3aee43501ed81a0904d0fa218e'
attributed="$(printf '%s' "${finding_body}" |
  grep -oE '/blob/[0-9a-f]{40}/' | head -1 |
  sed -E 's#^/blob/([0-9a-f]{40})/$#\1#')" || true
[ "${attributed}" = "${expected_head}" ] ||
  fail "documented blob-permalink attribution did not recover the reviewed head (got '${attributed}')"
# The clean pass names the SAME head 41s later, so recency must never decide between them.
# A here-string, not a pipe: `grep -q` exits at the first match, so the writer dies of SIGPIPE and
# `pipefail` reports THAT — the assertion failed while the fixture genuinely named the head.
grep -Fq -- "${expected_head:0:10}" <<<"${green_body}" ||
  fail "fixture clean-pass comment no longer names the same head; ordering trap not reproduced"

# The contract must be a required PR check, including when its own workflow wiring changes.
# #3733: distinguish fresh applicable availability evidence from the current PR's
# verdict/finding reads. A commit stales a review, not an ongoing account limit.
assert_prose "${constitution}" 'Read a lane'"'"'s quota state before spending a request on it' \
  "constitution does not require a read before spending a request"
assert_prose "${constitution}" 'readable with no write' \
  "availability discovery requires a spent request"
assert_prose "${constitution}" 'Do not latch that refusal for the whole run' \
  "an expired provider refusal could suppress the lane indefinitely"
assert_prose "${constitution}" 'An expired reset or a newer successful review in the same scope invalidates an older refusal' \
  "provider recovery cannot invalidate old unavailability evidence"
assert_prose "${constitution}" 'provider event time, scope and reset/recovery condition' \
  "availability evidence lacks provenance, scope or recovery"
assert_prose "${constitution}" 'A new head or review round does not reset an ongoing applicable service limit' \
  "a push forces a redundant first request to an unavailable provider"
assert_prose "${constitution}" 'uncertainty never establishes local-fallback eligibility' \
  "unknown availability could satisfy fallback eligibility"
assert_prose "${constitution}" 'Direct current-PR artifact reads remain mandatory before fallback' \
  "account-level service evidence could replace PR verdict/finding reads"
assert_prose "${constitution}" 'A bare aggregate DOWN label is insufficient' \
  "a lane-health label alone could establish fallback eligibility"
assert_prose "${constitution}" 'never whether a review is required' \
  "availability evidence could relax the review gate"
assert_section_prose "${constitution}" '**Read a lane' '**Only one provider request may be active at a time' \
  'newest same-head command-invocation reply' \
  "the quota probe omits direct provider refusal evidence"
assert_absent "${constitution}" 'a refusal never pre-empts the FIRST CodeRabbit request of a round' \
  "the mandatory first request contradicts verified unavailability"
assert_absent "${constitution}" 'Wait-and-retrigger is still preferred' \
  "a wait preference still parks finished work on quota timers"
assert_absent "${constitution}" 'all three lanes tried at the current head' \
  "fallback still requires doomed requests on exhausted lanes"
# An operative instruction cannot contradict the later fallback exception.
assert_section_prose "${constitution}" '**Incremental reviews' 'Codex reads the repo' \
  'fresh substantive review at the new head through the provider-or-local-review rules' \
  "incremental reviews force a doomed external request after every push (#3733)"
assert_prose "${maintenance_skill}" 'every push stales the verdict and requires a fresh substantive provider or local review' \
  "the run loop still mandates external re-requesting after every push (#3733)"
assert_prose "${constitution}" "verify current applicable unavailability, then stop requesting a \`DOWN\` lane" \
  "an aggregate DOWN label independently suppresses a provider (#3733)"
# #3319: the same-comment rule held only as prose, and lanes kept posting bare triggers that the
# disambiguator reads as the maintainer. The composer is the enforced path; both the constitution
# and the run loop must name it, and CI must execute its round-trip test.
assert_prose "${constitution}" 'Compose every review-request comment with' \
  "the constitution does not require the review-request composer, so bare triggers can return"
assert_prose "${maintenance_skill}" "compose it with \`.claude/scripts/review-request-comment.sh\`, never by hand" \
  "the run loop does not route review requests through the composer"
# #2894: the marker re-read is not atomic with the post, so two instances requested the same head
# and provider seconds apart (13 of 2,001 keys within 60 s, 2026-09-14 → 09-28). The atomic ref lock
# must be named where the request is made, in both the constitution and the run loop.
assert_prose "${constitution}" "Take the review-request lock immediately before posting, and stand down when it is held." \
  "the constitution does not require the atomic review-request lock before a request"
assert_prose "${constitution}" "Exit \`1\` means another instance is requesting that review: do not post" \
  "the constitution does not tell a lock loser to stand down"
# #5081: every measured lock refusal omitted --owner, and this step is the one runs follow, so it
# names the full argument form rather than the bare command.
assert_prose "${maintenance_skill}" "taking \`.claude/scripts/review-request-lock.sh acquire --repo <owner>/<repo> --pr <n> --head <headRefOid> --provider <cr|codex|bugbot> --owner <lane>-<worktree slug>\` and standing down on its exit \`1\`" \
  "the run loop does not take the review-request lock, with its required --owner, before posting"
# #3231: a refusal answers the request that drew it, never the head. On platform#3616 a duplicate
# request's refusal was recorded as the head's `cr:no-gate` 41 seconds after CodeRabbit had submitted
# a review of that head with two valid findings; Codex and Bugbot were then spent on it and the
# findings went unread. The rule and its guard must stand where the no-gate record is written, in
# the constitution and in the run loop.
no_gate_start='**Findings restart the loop; service failures advance it.**'
no_gate_end='**Local review round — when every lane is unavailable OR rate/billing limited**'
assert_section_prose "${constitution}" "${no_gate_start}" "${no_gate_end}" \
  'A refusal answers the request that drew it, never the head' \
  "the review loop attributes a refusal to the head, so a duplicate request's refusal hides the review the first request drew"
assert_section_prose "${constitution}" "${no_gate_start}" "${no_gate_end}" \
  'that head carries a delivered review and a refusal at the same time' \
  "the review loop does not say one head can carry both a served request and a refused duplicate"
assert_section_prose "${constitution}" "${no_gate_start}" "${no_gate_end}" \
  "before recording any \`<provider>:no-gate@<sha>\`, run [\`review-no-gate-guard.sh --repo <owner>/<repo> --pr <n> --head <headRefOid> --provider <cr|codex|bugbot>\`]" \
  "the review loop records a no-gate without first reading that lane's reviews at the head"
assert_section_prose "${constitution}" "${no_gate_start}" "${no_gate_end}" \
  'that review governs, whatever a later reply says' \
  "a later refusal can still outrank a review the lane already published at the head"
assert_section_prose "${constitution}" "${no_gate_start}" "${no_gate_end}" \
  "Exit \`2\` is UNKNOWN — a failed or partial read, or a head that has moved — and authorizes no record" \
  "a failed or partial read of the lane's reviews can still admit a no-gate record"
assert_section_prose "${constitution}" "${no_gate_start}" "${no_gate_end}" \
  'give the time of that resolution record, never the time of a request' \
  "a duplicate request's own time can narrow the round and hide the review the first request drew"
# Without this the gate's freshness bind (after the LATEST request) reads the served review as stale
# once a duplicate request exists, while the guard forbids the no-gate: the head has no way forward.
assert_section_prose "${constitution}" "${no_gate_start}" "${no_gate_end}" \
  'A duplicate request starts no new round' \
  "a duplicate request makes the review the first request drew stale, so the head can neither be green nor recorded as a no-gate"
assert_section_prose "${constitution}" "${no_gate_start}" "${no_gate_end}" \
  'a review that lands after a no-gate was recorded supersedes that record' \
  "the review loop does not say what happens to a no-gate recorded before the served request's review landed"
assert_prose "${maintenance_skill}" "only after \`.claude/scripts/review-no-gate-guard.sh\` exits \`0\` for that head and provider" \
  "the run loop persists a no-gate without the guard, so a duplicate request's refusal is recorded as the head's"

# Behavioural: the guard must reject the no-gate on the REAL head that exposed the defect, and the
# rejection must come from the review, not from the refusal. The fixture is the verbatim
# platform#3616 capture, so a change in what the lanes publish breaks this test.
no_gate_guard="${repo_root}/.claude/scripts/review-no-gate-guard.sh"
duplicate_fixture="${repo_root}/.claude/scripts/fixtures/no-gate-duplicate-request-platform-3616.json"
duplicate_head='c533c43f4d256e3470260fbf67fcdd1a51497b30'
[ -r "${duplicate_fixture}" ] || fail "the platform#3616 duplicate-request fixture is missing"
# The defect's two halves must both be in the capture: a CodeRabbit review of the head, then a
# CodeRabbit reply that did not complete a second request. Otherwise the case below proves nothing.
review_at="$(jq -r --arg head "${duplicate_head}" \
  '[.reviews[] | select(.user.login == "coderabbitai[bot]" and .commit_id == $head) | .submitted_at] | max // ""' \
  "${duplicate_fixture}")"
refusal_at="$(jq -r \
  '[.comments[] | select(.user.login == "coderabbitai[bot]" and (.body | contains("Action not completed"))) | .created_at] | max // ""' \
  "${duplicate_fixture}")"
[ -n "${review_at}" ] || fail "the fixture no longer carries a CodeRabbit review at the head"
[ -n "${refusal_at}" ] || fail "the fixture no longer carries the refusal that answered the duplicate request"
[[ "${refusal_at}" > "${review_at}" ]] ||
  fail "the fixture's refusal no longer follows its review; the duplicate-request case is not reproduced"
guard_rc=0
guard_out="$(bash "${no_gate_guard}" --input "${duplicate_fixture}" --head "${duplicate_head}" --provider cr)" || guard_rc=$?
[ "${guard_rc}" -eq 1 ] ||
  fail "the no-gate guard exited ${guard_rc} on a head carrying a review and a later refusal; the no-gate record is not rejected (#3231)"
grep -Fq "REVIEWED cr@${duplicate_head} FINDINGS review:" <<<"${guard_out}" ||
  fail "the no-gate guard rejected the record without naming the review that governs (got '${guard_out}')"
# Negative control: the same head with the review removed and only the refusal left must still admit
# the record, so the rejection above cannot come from a guard that refuses everything.
guard_rc=0
guard_out="$(jq 'del(.reviews[] | select(.user.login == "coderabbitai[bot]"))' "${duplicate_fixture}" |
  bash "${no_gate_guard}" --input - --head "${duplicate_head}" --provider cr)" || guard_rc=$?
if [ "${guard_rc}" -ne 0 ] || [ "${guard_out}" != "ADMIT cr@${duplicate_head}" ]; then
  fail "a head with only a refusal and no review no longer admits the no-gate record (exit ${guard_rc}, '${guard_out}'); the guard over-blocks"
fi
# A read that lost its reviews is UNKNOWN: neither a rejection nor, above all, an admission.
guard_rc=0
guard_out="$(jq 'del(.reviews)' "${duplicate_fixture}" |
  bash "${no_gate_guard}" --input - --head "${duplicate_head}" --provider cr 2>/dev/null)" || guard_rc=$?
if [ "${guard_rc}" -ne 2 ] || [ -n "${guard_out}" ]; then
  fail "a read that never returned the reviews was not reported UNKNOWN (exit ${guard_rc}, '${guard_out}')"
fi
# #2737: CodeRabbit published `success — Review completed` one second after its summary recorded
# `## Review failed`, with no review object at the head. The status therefore proves only that an
# attempt ended; the artifact decides, and an errored review advances the lane as a service failure.
assert_absent "${constitution}" "| \`Review completed\` | evidences a run |" \
  "the constitution still treats a 'Review completed' status as evidence that a review produced a result"
assert_absent "${constitution}" "\`Review completed\` says a run happened" \
  "the refusal read still says a 'Review completed' status means a review happened"
assert_prose "${constitution}" "\`Review completed\` is published over an errored review too — the artifact decides, never the status" \
  "the constitution does not warn that 'Review completed' accompanies an errored review"
assert_prose "${constitution}" "An auto-generated summary carrying \`## Review failed\` is a **service failure**: never a finding and never a green, so record \`cr:no-gate@<sha>\` and advance to the next lane" \
  "the constitution does not route an errored CodeRabbit review to cr:no-gate"
assert_prose "${constitution}" "for CodeRabbit, a summary carrying \`## Review failed\` is one" \
  "the review loop does not list an errored CodeRabbit review among the lane-advancing service failures"
assert_prose "${constitution}" 'latest-wins and keeps no history' \
  "the constitution does not say the CodeRabbit status can only corroborate at the moment it is read"
assert_absent "${surveyor}" "\`Review completed\` evidences a run;" \
  "the surveyor still treats 'Review completed' as evidence of a review result"
assert_prose "${surveyor}" "a \`## Review failed\` summary beside it is a service failure: \`cr:no-gate\`" \
  "the surveyor does not classify an errored CodeRabbit review as a service failure"
assert_absent "${maintenance_skill}" "beginning \`Review completed\` evidences a run" \
  "the run loop still treats 'Review completed' as evidence of a review result"
assert_prose "${maintenance_skill}" "a summary carrying \`## Review failed\` beside it is a service failure" \
  "the run loop does not classify an errored CodeRabbit review as a service failure"
test_inventory="$(bash "${repo_root}/.claude/scripts/run-affected-tests.sh" --root "${repo_root}" --all --list-json)" ||
  fail "cannot read the CI test inventory"
for suite in review-no-gate-guard review-request-comment review-provider-loop-contract; do
  jq -e --arg path ".claude/scripts/${suite}.test.sh" 'any(.[]; .path == $path)' <<<"${test_inventory}" >/dev/null ||
    fail "CI does not select the ${suite} test"
done

# These are inputs to the contract even when the script itself did not change.
for input in .claude/plugin-consumption/agentic-engineering-surveyor-diff.md '.claude/scripts/fixtures/**'; do
  awk -v input="${input}" '
    /^# test-inputs: / {
      for (i = 3; i <= NF; i++) if ($i == input) found = 1
    }
    END { exit !found }
  ' "${BASH_SOURCE[0]}" || fail "the review-provider contract must declare ${input} as a test input"
done

echo "review-provider loop contract: all assertions passed"
review_loop_test_finished=1
