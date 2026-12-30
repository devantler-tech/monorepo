#!/usr/bin/env bash
# test-inputs: .claude/agents/daily-maintainer.md .claude/agents/platform-security-surveyor.md
# test-inputs: .claude/agents/portfolio-surveyor.md .claude/guides/**
# test-inputs: .claude/loaders/portable-agentic-engineer.md
# test-inputs: .claude/plugin-consumption/agent-instances.json .claude/scripts/contract-text.sh
# test-inputs: .claude/scripts/foreground-poll-guard.sh
# test-inputs: .claude/scripts/foreground-poll-guard.test.sh .claude/scripts/kata-measure-date.sh
# test-inputs: .claude/scripts/kata-measure-date.test.sh
# test-inputs: .claude/scripts/pr-ownership-disclosure-go/**
# test-inputs: .claude/scripts/pr-ownership-disclosure.sh
# test-inputs: .claude/scripts/pr-ownership-disclosure.test.sh
# test-inputs: .claude/scripts/pr-worktree-holder.sh .claude/scripts/pr-worktree-holder.test.sh
# test-inputs: .claude/scripts/programmed-bot-review-exemption.sh
# test-inputs: .claude/scripts/surveyor-hook-dispatch.sh
# test-inputs: .claude/scripts/surveyor-hook-dispatch.test.sh .claude/settings.json
# test-inputs: .claude/skill-ownership-allowlist.tsv .claude/skills/portfolio-maintenance/SKILL.md
# test-inputs: .claude/skills/product-engineering/SKILL.md .claude/skills/products/**
# test-inputs: .github/workflows/ci.yaml AGENTS.md

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
classifier="${repo_root}/.claude/scripts/programmed-bot-review-exemption.sh"
surveyor="${repo_root}/.claude/agents/portfolio-surveyor.md"
surveyor_diff="${repo_root}/.claude/plugin-consumption/agentic-engineering-surveyor-diff.md"
# The contract is AGENTS.md plus every guide it indexes; these assertions span several guides.
constitution="$(mktemp)"
test_run_completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -f "${constitution}"
  if [ "${test_run_completed}" != 1 ]; then
    echo "portfolio-surveyor.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
"${repo_root}/.claude/scripts/contract-text.sh" >"${constitution}" ||
  {
    echo "portfolio surveyor contract: FAIL — cannot assemble the agent contract" >&2
    exit 1
  }
maintenance_skill="${repo_root}/.claude/skills/portfolio-maintenance/SKILL.md"
monorepo_skill="${repo_root}/.claude/skills/products/monorepo/SKILL.md"
product_engineering_skill="${repo_root}/.claude/skills/product-engineering/SKILL.md"
agent_skills_card="${repo_root}/.claude/skills/products/agent-plugins/SKILL.md"
ksail_card="${repo_root}/.claude/skills/products/ksail/SKILL.md"
platform_card="${repo_root}/.claude/skills/products/platform/SKILL.md"
platform_security_surveyor="${repo_root}/.claude/agents/platform-security-surveyor.md"
portable_loader="${repo_root}/.claude/loaders/portable-agentic-engineer.md"
instance_registry="${repo_root}/.claude/plugin-consumption/agent-instances.json"
# Test-only override permits a removed-input control without editing the live workflow.
ci_workflow="${PORTFOLIO_SURVEYOR_WORKFLOW:-${repo_root}/.github/workflows/ci.yaml}"

fail() {
  echo "portfolio surveyor contract: FAIL — $*" >&2
  exit 1
}

# Execution trust must use the verified bot accounts, not similarly named users. The org Apps
# botantler-1 and botantler-2 replaced the deleted ksail-bot (maintainer 2026-11-24).
# shellcheck disable=SC2016
grep -Fq '**Trusted authors, exact login match only:** `devantler`, `botantler-1[bot]`, `botantler-2[bot]`' "${repo_root}/AGENTS.md" ||
  fail "root execution trust does not name the exact botantler bot logins"
# shellcheck disable=SC2016
for identity in 'GitHub App ID `1025824`' 'bot account ID `185060876`' 'GraphQL alias `app/botantler-1`' \
  'GitHub App ID `4126012`' 'bot account ID `296234498`' 'GraphQL alias `app/botantler-2`'; do
  grep -Fq "${identity}" "${repo_root}/.claude/guides/trust-and-input.md" ||
    fail "botantler execution trust is missing the verified ${identity} binding"
done
# shellcheck disable=SC2016
grep -Fq 'The bare logins `botantler-1` and `botantler-2` and lookalikes are not trusted.' "${repo_root}/.claude/guides/trust-and-input.md" ||
  fail "botantler execution trust can admit a lookalike account"
# shellcheck disable=SC2016
! grep -Fq '`ksail-bot[bot]`' "${repo_root}/AGENTS.md" ||
  fail "root execution trust still names the deleted ksail-bot App"

if ! portfolio_surveyor_filter="$(
  awk '
    /^            portfolio-surveyor:/ { inblock = 1; found_start = 1; next }
    inblock && /^            [a-z0-9-]+:/ { found_end = 1; exit }
    inblock { print }
    END { if (!found_start || !found_end) exit 1 }
  ' "${ci_workflow}"
)"; then
  fail "could not extract the portfolio-surveyor path filter from ${ci_workflow}"
fi
grep -Fq -- "- '.claude/plugin-consumption/agent-instances.json'" <<<"${portfolio_surveyor_filter}" ||
  fail "instance registry changes do not trigger the portfolio-surveyor contract job"
grep -Fq -- "- '.claude/skills/portfolio-maintenance/SKILL.md'" <<<"${portfolio_surveyor_filter}" ||
  fail "maintenance skill changes do not trigger the portfolio-surveyor contract job"
grep -Fq -- "- '.claude/skills/products/**'" <<<"${portfolio_surveyor_filter}" ||
  fail "product card changes do not trigger the portfolio-surveyor contract job"

# The compatibility overlay carries a static repo list for live-set reconciliation. Every
# active product in the canonical Portfolio map must appear there, or the survey reports
# false REPO-SET-DRIFT immediately after a product is registered.
mapped_product_repos="$({
  awk -F '|' '
    /^## Portfolio map$/ { in_map = 1; next }
    /^## Stack map$/ { exit }
    in_map && /^\|/ {
      repo = $3
      gsub(/^ +| +$/, "", repo)
      if (repo ~ /\*\*archived /) next
      if (repo ~ /^`devantler-tech\/[^`]+`/) {
        sub(/^`devantler-tech\//, "", repo)
        sub(/`.*/, "", repo)
        print repo
      }
    }
  ' "${constitution}"
} | LC_ALL=C sort -u)"

for annotated_product_repo in homebrew-tap agent-plugins; do
  grep -Fxq "${annotated_product_repo}" <<<"${mapped_product_repos}" ||
    fail "portfolio-map parser omits active annotated repository: ${annotated_product_repo}"
done
if grep -Fxq 'reusable-workflows' <<<"${mapped_product_repos}"; then
  fail 'portfolio-map parser includes an explicitly archived repository'
fi

overlay_repos="$({
  awk '
    /The list:$/ { in_list = 1; next }
    in_list && /^Archived repos / { exit }
    in_list {
      line = $0
      while (match(line, /`[^`]+`/)) {
        print substr(line, RSTART + 1, RLENGTH - 2)
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' "${surveyor}"
} | LC_ALL=C sort -u)"

missing_product_repos="$(comm -23 \
  <(printf '%s\n' "${mapped_product_repos}") \
  <(printf '%s\n' "${overlay_repos}"))"
[ -z "${missing_product_repos}" ] ||
  fail "surveyor overlay omits mapped portfolio repos: $(printf '%s' "${missing_product_repos}" | tr '\n' ' ')"

echo "portfolio surveyor contract: portfolio-map coverage assertion passed"

# Every product in the canonical Portfolio map must have its maintenance card indexed in
# portfolio-maintenance/SKILL.md, so the run loop loads its maintenance guidance.
# Legitimate multi-repo cards (templates, applications, agent-plugins, github-actions) are
# resolved explicitly to their shared card; org defaults (.github) carries no maintenance card.
mapped_product_cards="$({
  awk -F '|' '
    /^## Portfolio map$/ { in_map = 1; next }
    /^## Stack map$/ { exit }
    in_map {
      if ($0 ~ /\*\*archived /) next
      if (match($0, /\[product card\]\(\.?\/?\.claude\/skills\/products\/([^\/]+)\/SKILL\.md\)/)) {
        match_str = substr($0, RSTART, RLENGTH)
        sub(/^\[product card\]\(\.?\/?\.claude\/skills\/products\//, "", match_str)
        sub(/\/SKILL\.md\)$/, "", match_str)
        print match_str
        next
      }
      if ($0 !~ /^\|/) next
      repo = $3
      gsub(/^ +| +$/, "", repo)
      if (repo ~ /^`devantler-tech\/[^`]+`/) {
        sub(/^`devantler-tech\//, "", repo)
        sub(/`.*/, "", repo)
        if (repo == ".github") next
        if (repo == "actions") { print "github-actions"; next }
        if (repo ~ /^(agent-plugins|setup-agent-skills-action|update-agent-skills-action|guard-installed-skill-edits-action)$/) {
          print "agent-plugins"; next
        }
        if (repo ~ /-template$/) { print "templates"; next }
        if (repo == "ksail-cluster-action") { print "ksail"; next }
        if (repo == "wedding-app" || repo == "ascoachingogvaner" || repo == "eksempelby-cykler" || repo == "unifi") { print "applications"; next }
        print repo
      }
    }
  ' "${constitution}"
} | LC_ALL=C sort -u)"

while IFS= read -r card; do
  [ -f "${repo_root}/.claude/skills/products/${card}/SKILL.md" ] ||
    fail "mapped product card does not exist on disk: .claude/skills/products/${card}/SKILL.md"
done <<<"${mapped_product_cards}"

indexed_cards_from() {
  awk '
    /Products → cards:/ { in_cards = 1 }
    in_cards && /^$/ { in_cards = 0 }
    in_cards {
      line = $0
      while (match(line, /\[[^]]+\]\(\.\.\/products\/([^\/]+)\/SKILL\.md\)/)) {
        match_str = substr(line, RSTART, RLENGTH)
        sub(/^\[[^]]+\]\(\.\.\/products\//, "", match_str)
        sub(/\/SKILL\.md\)$/, "", match_str)
        print match_str
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' | LC_ALL=C sort -u
}

missing_cards_in() {
  comm -23 <(printf '%s\n' "${mapped_product_cards}") <(indexed_cards_from)
}

missing_product_cards="$(missing_cards_in <"${maintenance_skill}")"
[ -z "${missing_product_cards}" ] ||
  fail "maintenance run loop product index omits mapped product cards: $(printf '%s' "${missing_product_cards}" | tr '\n' ' ')"

# Negative control: remove the cloudflare link from the real skill text and run the same
# parser and comparison over it, so a parser that ignores the file cannot pass.
grep -Fq '[cloudflare](../products/cloudflare/SKILL.md)' "${maintenance_skill}" ||
  fail "negative control precondition failed: the maintenance skill does not link the cloudflare card"
# A here-string, not a pipe: a parser that stops reading stdin must fail on the message
# below, not on a silent SIGPIPE from pipefail.
skill_without_cloudflare="$(sed 's#\[cloudflare\](\.\./products/cloudflare/SKILL\.md)##' "${maintenance_skill}")"
simulated_missing_cards="$(missing_cards_in <<<"${skill_without_cloudflare}")"
[ "${simulated_missing_cards}" = 'cloudflare' ] ||
  fail "negative control failed: removing the cloudflare link did not report cloudflare as missing (got: ${simulated_missing_cards:-<empty>})"

echo "portfolio surveyor contract: product-card index coverage assertion passed"

for security_definition in "${platform_card}" "${platform_security_surveyor}"; do
  grep -Fq 'Kubescape CR LISTs return spec-stripped skeletons.' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} can mistake a Kubescape LIST skeleton for empty scanner output"
  grep -Fq 'sample 2–3 objects per surface' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} does not require direct per-object Kubescape payload checks"
  grep -Fq 'directly GET every object whose payload contributes' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} can extrapolate cluster-wide findings from a liveness sample"
  # Literal Markdown code spans; command substitution is intentionally disabled.
  # shellcheck disable=SC2016
  grep -Fq 'both named `vulnerabilitymanifests` and their corresponding' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} does not require direct reads of both CVE object types"
  grep -Fq '(Grype matches or scanner version metadata) with coherent paired summaries' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} can accept manifest matches paired with an incoherent CVE summary"
  grep -Fq 'LIST metadata for coverage and freshness' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} does not define a bounded use for Kubescape LISTs"
  grep -Fq 'current workload/container inventory' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} can miss workloads with no vulnerability result object"
  grep -Fq 'report the cluster-wide result as unavailable or partial' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} can overclaim cluster-wide findings when bounded proof is unavailable"
  grep -Fq 'posture, CVE, and runtime each report unavailable or partial' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} does not represent bounded proof failures for every Kubescape surface"
  # Literal Markdown code spans; command substitution is intentionally disabled.
  # shellcheck disable=SC2016
  grep -Fq 'Every confirmed partial coverage gap must also appear in `deltas_needing_action`' "${security_definition}" ||
    fail "${security_definition#"${repo_root}/"} can report a scanner blind spot without making it actionable"
done

grep -Fq 'posture: score <x|unavailable:why>' "${platform_security_surveyor}" ||
  fail "platform security digest cannot represent unavailable posture findings"
grep -Fq 'coverage: posture=<complete|PARTIAL:why>' "${platform_security_surveyor}" ||
  fail "platform security digest does not expose per-surface coverage"
grep -Fq 'cve: crit/high all=<a>/<b>|<unavailable:why>' "${platform_security_surveyor}" ||
  fail "platform security digest cannot represent unavailable CVE findings"
grep -Fq 'runtime: <n|unavailable:why> new detections' "${platform_security_surveyor}" ||
  fail "platform security digest cannot represent unavailable runtime findings"
# An incoherent CVE pair is neither proven nor absent. Without a PARTIAL state the
# only choices are `yes` and `BROKEN`, so the digest reports a healthy scanner over
# evidence the prose has already called not-healthy.
grep -Fq 'cve=<yes|PARTIAL:why|BROKEN:why>' "${platform_security_surveyor}" ||
  fail "platform security digest has no PARTIAL state, so incoherent CVE evidence reads as a live scanner"
grep -Fq "report \`scanners_alive: cve=PARTIAL:<why>\`" "${platform_security_surveyor}" ||
  fail "platform security surveyor does not route an incoherent CVE pair to the PARTIAL state"

[[ -x "${classifier}" ]] || fail "programmed-bot exemption classifier is missing or not executable"
grep -Fq '.claude/scripts/programmed-bot-review-exemption.sh' "${surveyor}" ||
  fail "surveyor does not delegate exemption decisions to the exact classifier"
grep -Fq 'programmed agent-skills updater PRs' "${constitution}" ||
  fail "constitution does not exempt programmed agent-skills updater PRs from review"
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq 'agent-plugins` updater PRs require semantic review' "${constitution}" ||
  fail "constitution can still send marketplace instruction updates through the no-review path"
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq '`app/botantler-1` and `app/botantler-2` are trusted authors, and their review waiver stays narrow: it covers only programmed agent-skills updater PRs' "${constitution}" ||
  fail "constitution either misses botantler updater PRs or widens the Apps' review waiver"
# The token broker mints each token from whichever botantler App has more rate limit left (ADR 0020),
# so a programmed PR may come from either App and the classifier accepts both (monorepo#5227). Rules
# that name only botantler-1 send a botantler-2 programmed PR to review it does not need, so the
# trust gate, the trust guide and the merge policy must name both — and the trust guide must still
# send every other PR from either App down the ordinary reviewed path. Each rule is read from the one
# section it must live in, so the same words elsewhere cannot stand in for it, and a missing section
# fails. Line wrapping is joined, since these sentences wrap.
# trust_section FILE HEADING: the section whose heading starts with HEADING, on one line; empty if absent.
trust_section() {
  awk -v heading="$2" '
    /^#+ / {
      match($0, /^#+/)
      if (on && RLENGTH <= depth) exit
      if (!on && index($0, heading) == RLENGTH + 2) { on = 1; depth = RLENGTH }
    }
    on' "${repo_root}/$1" | tr '\n' ' ' | tr -s ' '
}
# require_trust_rule FILE HEADING RULE
require_trust_rule() {
  local section
  section="$(trust_section "$1" "$2")"
  [[ -n "${section}" ]] || fail "$1 has no '$2' section, so its botantler rule cannot be checked"
  case "${section}" in
  *"$3"*) ;;
  *) fail "the '$2' section of $1 does not name both botantler Apps: missing '$3'" ;;
  esac
}
# shellcheck disable=SC2016
require_trust_rule AGENTS.md 'Trust gate — who may be auto-driven' \
  'A programmed `app/botantler-1` or `app/botantler-2` PR skips review only when `.claude/scripts/programmed-bot-review-exemption.sh` exempts it.'
# shellcheck disable=SC2016
require_trust_rule .claude/guides/trust-and-input.md 'Trust gate — who may be auto-driven' \
  'Any other `app/botantler-1` or `app/botantler-2` PR follows the ordinary trusted-author path, with review.'
# shellcheck disable=SC2016
require_trust_rule .claude/guides/merge-policy.md 'Dependency-automation and programmed bot PRs' \
  'authored by `app/botantler-1` or `app/botantler-2` on `bump-<cask>-<version>`'
# shellcheck disable=SC2016
require_trust_rule .claude/guides/merge-policy.md 'Dependency-automation and programmed bot PRs' \
  'authored by `app/botantler-1` or `app/botantler-2` and changing only their generated installed-skill roots'
# The AGENTS.md trust gate trusts the App for every classifier-qualified programmed PR, so the
# trust guide must grant the tap's Cask bump too, or the two give conflicting execution trust.
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq 'updater PRs and the tap'"'"'s own Cask bump PRs.**' "${repo_root}/.claude/guides/trust-and-input.md" ||
  fail "trust guide does not grant the classifier-qualified tap Cask bump PRs the AGENTS.md trust gate names"
grep -Fq 'green_review=exempt-programmed-bot' "${surveyor}" ||
  fail "surveyor cannot report a programmed bot review exemption"

# The classifier's arms compare the author against the GraphQL App spelling (`app/botantler-1`),
# but the deepening query the surveyor runs is REST, which reports the same
# identity as `botantler-1[bot]`. Passing the REST spelling is a WELL-FORMED payload that simply
# fails to match, so the classifier exits 1 — "external/static-only candidate" — and the surveyor
# reports a trusted release bump as review-bearing. That spends a metered review lane (CodeRabbit,
# Codex weekly, Bugbot monthly) on a PR the carve-out exists to keep off them. A malformed payload
# would exit 2, so a 1 localises the fault to argument construction rather than a missing field.
# Measured on ksail#6625 at head b31be12e7f (monorepo#2991).
grep -Fq 'app/<slug>' "${surveyor}" ||
  fail "surveyor does not tell the caller which author spelling the exemption classifier compares against (monorepo#2991)"
# Presence of the correct spelling alone is a weak guard: a later rewrite could keep `app/<slug>`
# and drop the warning, restoring the ambiguity this fixes. Pin the REST form that must be refused
# and the consequence that makes refusing it matter, so the assertion tracks the whole contract.
grep -Fq '<slug>[bot]' "${surveyor}" ||
  fail "surveyor does not name the REST author spelling that must NOT be passed (monorepo#2991)"
grep -Fq 'matches no arm' "${surveyor}" ||
  fail "surveyor does not state that the REST spelling is well-formed but matches no classifier arm, so the cost of the mistake is invisible (monorepo#2991)"
# Every arm compares the App spelling now: the tap's Cask bump PRs are App-authored (homebrew-tap#2568)
# and the arms that compared a plain `devantler` login for the retired GoReleaser and World at Ruin
# cask PRs are gone. A surveyor still told to pass `devantler` for the tap would read every bump PR
# exit 1 and spend the metered lanes the carve-out protects, so pin both the new spelling and the
# absence of the old instruction.
grep -Fq "for the ksail, platform and agent-plugins updaters and the tap's Cask bump PRs" "${surveyor}" ||
  fail "surveyor does not tell the caller to pass app/botantler-1 or app/botantler-2 for the tap's Cask bump PRs (homebrew-tap#2568)"
# Either App may open those PRs (ADR 0020), so the caller passes whichever one did. A surveyor told
# to pass only app/botantler-1 would hand the classifier the wrong author for a botantler-2 PR.
# shellcheck disable=SC2016
grep -Fq '(`app/botantler-1` or `app/botantler-2`, whichever opened the PR,' "${surveyor}" ||
  fail "surveyor does not tell the caller to pass whichever botantler App opened the PR (monorepo#5227)"
if grep -Fq 'for the homebrew-tap cask arms' "${surveyor}"; then
  fail "surveyor still prescribes a plain devantler login for the retired homebrew-tap cask arms (homebrew-tap#2568)"
fi
# An empty review object is the container GitHub creates for a reply to an existing
# review thread. It is authored by the bot, anchored to the current head, and has zero
# findings — so a green-review test that does not require a substantive body reports a
# clean review on a PR that had none, and a run following the digest merges unreviewed
# work. Measured live on platform#2973.
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq 'object **whose own `body` BEGINS WITH the recognised CodeRabbit review-artifact marker' "${surveyor}" ||
  fail "surveyor can count an empty CodeRabbit reply container as a green review"
grep -Fq 'An EMPTY review object is a reply container, not a review' "${surveyor}" ||
  fail "surveyor does not name the empty-review-container trap"
# A non-empty body is not enough, and neither is pairing it with the head's status: a run
# completing and *some* object carrying text are independent facts, so a non-empty reply
# container can satisfy both while no review of that object exists. Measured on
# monorepo#2677, where one head carried a bodylen=0 container AND a real review under a
# single `Review completed` status. The object must be identified positively instead.
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq '`**Actionable comments posted:`' "${surveyor}" ||
  fail "surveyor does not positively identify a CodeRabbit review artifact, so a non-empty non-review body still passes"
grep -Fq 'the status only proves a run completed' "${surveyor}" ||
  fail "surveyor treats the head status as proof the matched object is a substantive review"
# 🔴 RETIRED (monorepo#3015): this used to require `fails closed to `none`` for a head carrying no
# CodeRabbit status. That is the WRONG direction — an absent status, like the portfolio-wide
# `Review skipped: automatic reviews are disabled` default, is UNINFORMATIVE rather than evidence
# that no review ran. `ksail` and `actions` publish no CodeRabbit commit status at all (unfiltered
# controls: zero commit statuses; 43 check-runs on the `ksail` head, none of them CodeRabbit), so
# failing closed there reports `green_review=none` over every real review and burns weekly-limited
# Codex and monthly-limited Bugbot on an already-reviewed head. The protection that guard was
# credited with — catching a refusal whose refreshed summary names the current head — is preserved
# and strengthened below, because it now reads the DURABLE reply body instead of a status that is
# transient and has been measured losing a refusal (platform#3344 @ e94216b3).
# These four phrases carry no backticks, so they need no SC2016 suppression. The retired-phrase
# check below does contain a Markdown code span; it is built with ANSI-C quoting rather than
# suppressed, so ShellCheck stays fully enabled on this file (never disable a check — fix the cause).
grep -Fq 'uninformative status' "${surveyor}" ||
  fail "surveyor lost the uninformative-status class, so an absent or auto-review-disabled CodeRabbit status defeats a real green (#3015)"
grep -Fq 'no CodeRabbit status at all' "${surveyor}" ||
  fail "surveyor does not name the ABSENT-status case that must not defeat a green (#3015)"
# DIRECTION, not just vocabulary. The two checks above are presence-only, so the surveyor could name
# the uninformative class and then say it DEFEATS a green and still pass — the original defect
# restored in the one document that actually emits `green_review` (CodeRabbit, #3016). Single-line
# literal: this suite greps without the whitespace normalisation the loop contract applies.
grep -Fq 'must NOT defeat' "${surveyor}" ||
  fail "surveyor names the uninformative-status class but never states that it must not defeat a green (#3015)"
grep -Fq 'newest same-head command-invocation reply' "${surveyor}" ||
  fail "surveyor does not scope the refusal read to a positively identified command-invocation reply, so any durable bot comment mentioning a limit would veto a green (#3015)"
grep -Fq 'at least as new as the' "${surveyor}" ||
  fail "surveyor does not bind the not-run marker to this request, so a spent refusal from an earlier round vetoes a genuine later green (#3015)"
retired_phrase=$'fails closed to `none`'
if grep -Fq -- "${retired_phrase}" "${surveyor}"; then
  fail "surveyor still fails an absent CodeRabbit status closed to none — retired by #3015"
fi
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq 'the `description` is the discriminator, never the state' "${surveyor}" ||
  fail "surveyor can read a CodeRabbit status state=success as proof a review ran"
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
# Exit 3 is no longer marketplace-only: an installed-skill update carrying a skill this suite does
# not own reaches it too, so pinning the `agent-plugins` phrasing would re-stale the moment that
# path fires.
grep -Fq 'Exit 3 means a genuine, trusted updater PR that still requires' "${surveyor}" ||
  fail "surveyor cannot distinguish review-bearing updater PRs from untrusted lookalikes"
grep -Fq 'installed-skill' "${surveyor}" ||
  fail "surveyor does not cover the installed-skill route to a review-required updater PR"
# Both botantler Apps are candidates (ADR 0020, monorepo#5227): naming only one would leave the
# other App's programmed PRs unrouted to the classifier, waiting on a review they do not need.
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq '`botantler-1[bot]` and `botantler-2[bot]` are candidates only for the programmed agent-skills updater classifier' "${surveyor}" ||
  fail "surveyor either misses a botantler App's updater PRs or trusts the Apps outside the programmed path"
# shellcheck disable=SC2016
grep -Fq 'candidate-only `botantler-1[bot]` and `botantler-2[bot]` updater rows' "${surveyor}" ||
  fail "surveyor does not enumerate both botantler Apps' candidate updater rows"
# A non-matching PR from either App is still an ordinary trusted-author PR, deepened and reviewed.
surveyor_flat="$(tr '\n' ' ' <"${surveyor}" | tr -s ' ')"
# shellcheck disable=SC2016
case "${surveyor_flat}" in
*'A `botantler-1[bot]` or `botantler-2[bot]` PR that does not match that shape is simply an ordinary trusted-author PR'*) ;;
*) fail "surveyor does not send a non-candidate PR from either botantler App down the ordinary trusted-author path" ;;
esac
# The branch/title predicate selects a CLASSIFIER candidate. Letting it also gate whether the row is
# deepened at all leaves a non-matching botantler PR declared statically reviewable and mergeable
# while carrying no pentad and no active-work evidence — invisible rather than assessed.
grep -Fq 'The branch/title test gates the CLASSIFIER, never the deepening' "${surveyor}" ||
  fail "surveyor can skip deepening a non-updater botantler PR instead of treating it as external"
grep -Fq 'ordinary trusted-author deepening path' "${surveyor}" ||
  fail "surveyor does not route a non-candidate botantler PR through the ordinary deepening path"
for search_identity in 'botantler-1[bot]' 'botantler-2[bot]'; do
  grep -Fq "${search_identity}" "${surveyor}" ||
    fail "surveyor does not recognize the exact botantler App identity ${search_identity} returned by search"
done
# The activity endpoint returns one page across EVERY ref, so a client-side ref filter is outrun by
# unrelated traffic: the branch's push falls off the page and `pushed:` reads unknown — likeliest
# exactly when a live ownership window would have parked the PR.
grep -Fq 'ref=refs/heads/<headRefName>' "${surveyor}" ||
  fail "surveyor filters repository activity client-side, so a busy repo hides a recent head push"
grep -Fq "Filter by \`ref\` in the REQUEST, not only in the \`jq\`" "${surveyor}" ||
  fail "surveyor does not require server-side ref filtering on the push lookup"
# The push-time read is run, not just found (monorepo#4457): the filter the overlay prescribes is
# taken from it verbatim and applied to activity lists shaped like the API's, newest first. A branch
# that was deleted and recreated must read its creation, never a push from its previous life.
activity_line="$(grep -F '"repos/<owner>/<name>/activity"' "${surveyor}" | head -n 1)"
activity_filter="$(sed -n "s/.*--jq '\\(.*\\)'\`.*/\\1/p" <<<"${activity_line}")"
[ -n "${activity_filter}" ] || fail "could not extract the push-time jq filter from the surveyor overlay"
push_time() { # push_time <activity JSON> — what the overlay's filter reads from it, or `error`
  jq -r "${activity_filter}" <<<"$1" 2>/dev/null || printf 'error\n'
}
expect_push_time() { # expect_push_time <case> <activity JSON> <expected>
  local got
  got="$(push_time "$2")"
  [ "${got}" = "$3" ] || fail "push-time read, $1: got '${got}', want '$3'"
}
if [ -n "${activity_filter}" ]; then
  expect_push_time "a branch recreated after an old push and a deletion reads its creation" \
    '[{"activity_type":"branch_creation","timestamp":"2026-10-23T02:33:24Z"},{"activity_type":"branch_deletion","timestamp":"2026-10-22T23:33:35Z"},{"activity_type":"push","timestamp":"2026-10-22T08:48:45Z"}]' \
    2026-10-23T02:33:24Z
  expect_push_time "a branch created with no push yet reads its creation" \
    '[{"activity_type":"branch_creation","timestamp":"2026-10-23T02:33:24Z"}]' 2026-10-23T02:33:24Z
  expect_push_time "an ordinary push after the creation reads the push" \
    '[{"activity_type":"push","timestamp":"2026-10-23T03:00:00Z"},{"activity_type":"branch_creation","timestamp":"2026-10-23T02:33:24Z"}]' \
    2026-10-23T03:00:00Z
  expect_push_time "a forced push reads the forced push" \
    '[{"activity_type":"force_push","timestamp":"2026-10-23T04:00:00Z"},{"activity_type":"push","timestamp":"2026-10-23T03:00:00Z"}]' \
    2026-10-23T04:00:00Z
  expect_push_time "a newest deletion reads null (pushed:unknown), never the push before it" \
    '[{"activity_type":"branch_deletion","timestamp":"2026-10-23T05:00:00Z"},{"activity_type":"push","timestamp":"2026-10-23T03:00:00Z"}]' null
  expect_push_time "an activity list with no push or creation reads null" \
    '[{"activity_type":"merge_queue_merge","timestamp":"2026-10-23T05:00:00Z"}]' null
  expect_push_time "an empty activity list reads null" '[]' null
  expect_push_time "a response that is not an activity list is an error, never a time" '{"message":"Not Found"}' error
  # Ablation: the push-only filter this replaced reads the previous life's push on the first case.
  activity_filter='[.[]|select(.activity_type=="push" or .activity_type=="force_push")][0].timestamp'
  [ "$(push_time '[{"activity_type":"branch_creation","timestamp":"2026-10-23T02:33:24Z"},{"activity_type":"push","timestamp":"2026-10-22T08:48:45Z"}]')" = 2026-10-22T08:48:45Z ] ||
    fail "push-time ablation: the push-only filter no longer shows the defect, so the cases above prove nothing"
fi
# `none` is a merge blocker, so a diff with nothing to run must have its own state or the whole
# external docs/typo class is reported permanently blocked.
grep -Fq 'behaviour_observed=<check-name|static|none|unknown>' "${surveyor}" ||
  fail "surveyor digest cannot represent a static evaluation, so no-runtime-surface PRs read blocked"
grep -Fq 'That observation has THREE outcomes, not two' "${surveyor}" ||
  fail "surveyor does not distinguish nothing-to-exercise from nothing-exercises-it"
grep -Fq '/pulls/<n>/commits' "${surveyor}" ||
  fail "surveyor does not fetch complete current-head commit provenance"
grep -Fq 'Dependency-automation PRs are conditional operate work' "${constitution}" ||
  fail "constitution does not make stalled Renovate/Dependabot PRs actionable"
grep -Fq "exact author matches the registered instance's identity on the API surface being read" "${constitution}" ||
  fail "constitution does not authenticate the exact registered author on the surface being read"
grep -Fq 'REST, GraphQL and CLI author fields use their own registered values' "${constitution}" ||
  fail "constitution conflates author spellings across API surfaces"
grep -Fq 'a registered sibling with that capability performs the scoped hygiene' "${constitution}" ||
  fail "merge policy does not bind metadata handoff to a registered sibling with the verified capability"
# Every registered instance needs an explicit author on every consumed surface. A provider name
# or search qualifier cannot fill a missing REST/GraphQL author mapping.
jq -e '
  .instances | type == "object" and length > 0 and
  ([.[].namespace] as $names |
    all($names[]; type == "string" and length > 0) and
    (($names | unique | length) == ($names | length)))
' "${instance_registry}" >/dev/null ||
  fail "every instance must have its own non-empty registered namespace"
for author_surface in cli rest graphql search; do
  jq -e --arg surface "$author_surface" '
    .instances | type == "object" and length > 0 and
    all(.[]; (.furtherAuthors | . == null or type == "array") and
      all((.authors, (.furtherAuthors // [])[])[$surface]; type == "string" and length > 0))
  ' "${instance_registry}" >/dev/null ||
    fail "an instance is missing its exact ${author_surface} author mapping"
done
# EVERY merge mutation carries both pins. `--auto` needs the head pin more than a direct merge does:
# arming defers the merge until checks settle, so a trusted App pushing inside that window gets its
# unevaluated commit merged by the arming already performed.
for merge_mutation in \
  'gh pr merge <n> --repo devantler-tech/<repo> --auto --squash --match-head-commit <sha>' \
  'gh pr merge <n> --repo devantler-tech/<repo> --auto --match-head-commit <sha>'; do
  grep -Fq "${merge_mutation}" "${constitution}" ||
    fail "an App auto-merge path omits --match-head-commit, so it can merge an unevaluated head"
done
# This pinned "`--auto` needs the head pin MORE than the direct merge does" until 2026-08-12. That
# sentence carried a false rider — that the pin makes GitHub refuse a merge of a head pushed after
# arming — and the rider was withdrawn, so pinning the sentence would have held the contract to a
# claim it no longer makes. The PROPERTY worth guarding is unchanged and is what this now asserts:
# that arming widens the evaluated-head gap to however long CI takes.
grep -Fq "\`--auto\` has the widest exposure window" "${constitution}" ||
  fail "constitution does not explain why arming auto-merge widens the evaluated-head gap"
grep -Fq 'Promotion is never gated on who opened the PR' "${constitution}" ||
  fail "self-promotion incorrectly depends on an author's provider"
grep -Fq 'Author trust decides EXECUTION, never deepening' "${surveyor}" ||
  fail "reference surveyor uses author trust to hide PRs from deepening"
grep -Fq "Read the checkout's [AGENTS.md]" "${portable_loader}" ||
  fail "portable loader does not inherit portfolio scope and delivery gates from the consumer"
grep -Fq 'Resolve this instance and its capabilities from the consumer contract' "${portable_loader}" ||
  fail "portable loader does not resolve the instance and its verified capabilities"
grep -Fq 'permissions, branch namespaces, or billing from a provider name' "${portable_loader}" ||
  fail "portable loader permits inferred provider authority"
grep -Fq 'Keep unknown or unsupported authority closed for the affected action' "${portable_loader}" ||
  fail "portable loader does not fail closed on unavailable authority"
grep -Fq -- "- '.claude/loaders/portable-agentic-engineer.md'" <<<"${portfolio_surveyor_filter}" ||
  fail "portable loader changes do not trigger the portfolio surveyor contract job"
# Untouched bot output keeps its established automation review path, but any agent adaptation must
# restore semantic review. Provenance is therefore a required survey input, and merge authority is
# head-pinned rather than forbidden.
grep -Fq 'bot-generated head keeps the repository automation' "${constitution}" ||
  fail "constitution does not preserve the existing untouched-bot review path"
grep -Fq 'adaptation commit restores the ordinary current-head semantic-review gate' "${constitution}" ||
  fail "constitution lets an adapted dependency PR bypass semantic review"
grep -Fq 'convert the PR to draft before the first adaptation push' "${constitution}" ||
  fail "constitution does not draft-fence adapted dependency PRs before a push"
grep -Fq 'Draft state is the durable fence' "${constitution}" ||
  fail "constitution relies on reversible auto-merge disarming for adaptations"
grep -Fq 'collect complete commit provenance' "${surveyor}" ||
  fail "surveyor cannot distinguish untouched bot output from an agent adaptation"
grep -Fq 'arm or execute the repository' "${constitution}" ||
  fail "constitution does not authorize head-pinned completion of a stalled dependency PR"
grep -Fq 'HEAD-MATCH DECIDES FIRST' "${surveyor}" ||
  fail "surveyor may rank the two Codex outcome surfaces by recency instead of by head sha"
grep -Fq 'Same-sha tie-break: FINDINGS WIN' "${surveyor}" ||
  fail "surveyor leaves two Codex artifacts at the same head undecided — traversal order picks the row"
grep -Fq 'starts with** the extracted sha' "${surveyor}" ||
  fail "surveyor does not state the Codex head match as a prefix of headRefOid"
# The marker sha is abbreviated, so an equality rule against the full 40-character oid can never
# hold — it would mis-report every green Codex review as stale. Guard the regression directly.
if grep -Fq "any major issues\` and that sha equals \`headRefOid\`" "${surveyor}"; then
  fail "surveyor compares the abbreviated Codex marker to headRefOid by equality — never satisfiable"
fi
# A non-matching but well-formed marker is a review of an OLDER head, not an absent review.
# Collapsing it to `none` hides a real artifact and provokes a needless re-request.
grep -Fq "report it \`codex-stale@<sha>\`, never \`none\`" "${surveyor}" ||
  fail "surveyor may report a well-formed non-matching Codex marker as none instead of codex-stale"
grep -Fq 'absent,' "${surveyor}" ||
  fail "surveyor does not reserve none for an absent/malformed/too-short marker"
# Bugbot publishes BOTH "I found issues" and "I failed to run" as `conclusion: neutral`;
# only `output.title` separates them (measured 2026-07-21: 25 real reviews, then 34 consecutive
# `Error` runs). A rule keyed on `conclusion` alone reports a dead lane as a findings row, which
# hides the outage from the fallback ladder and sends the run hunting for comments that do not exist.
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq '`green_review` as `none`, NOT as findings' "${surveyor}" ||
  fail "surveyor may route a failed Bugbot run to the findings state instead of to no-review"
grep -Fq 'bugbot-error@<sha>' "${surveyor}" ||
  fail "surveyor has no state for a Bugbot run that never happened"
grep -Fq '**Reviewed commit:**' "${surveyor}" ||
  fail "surveyor does not teach Codex comment-form greens (#2244 AC1)"
grep -Fq 'not-requested@' "${surveyor}" ||
  fail "surveyor does not distinguish not-requested from none (#2244 AC2)"
grep -Fq 'not-requested@' "${maintenance_skill}" ||
  fail "portfolio-maintenance skill omits not-requested green_review state (#2244)"
# Classification semantics (not mere token presence): zero TOTAL artifacts → not-requested;
# artifacts present with no current-head match → evidence-bearing none(...). Counting only
# current-head matches would misclassify a stale-green PR as never-requested.
grep -Fq 'count **total** review-output artifacts on the PR' "${surveyor}" ||
  fail "surveyor does not define not-requested from total (any-SHA) artifact counts"
grep -Fq 'zero current-head matches alone is not enough' "${surveyor}" ||
  fail "surveyor may treat zero current-head matches as not-requested when stale artifacts exist"
grep -Fq 'every **total** review-output count on the PR is zero' "${maintenance_skill}" ||
  fail "maintenance skill does not require total (any-SHA) zero for not-requested"
grep -Fq 'artifacts that **exist on the PR** but do not match the current head' "${maintenance_skill}" ||
  fail "maintenance skill does not define none(...) from existing artifacts with no head match"
# #2561: per-LANE review health must reach the digest. The surveyor's read-only guard cannot run the
# lane-health script, so the run loop's Survey step completes the digest with it. Scope the check to
# that section so a mention elsewhere (e.g. the review-request steps) cannot satisfy it.
survey_section="$(awk '/^## 1\. Survey/{on=1;next} /^## 2\. /{on=0} on' "${maintenance_skill}")"
[[ -n "${survey_section}" ]] ||
  fail "could not extract the Survey section from the portfolio-maintenance skill"
grep -Fq '.claude/scripts/review-lane-health.sh' <<<"${survey_section}" ||
  fail "Survey step does not complete the digest with review-lane-health.sh (#2561)"
grep -Fq 'LANE-HEALTH' <<<"${survey_section}" ||
  fail "Survey step does not name the LANE-HEALTH digest lines (#2561)"
grep -Fq "verify current applicable unavailability, then stop requesting a \`DOWN\` lane" <<<"${survey_section}" ||
  fail "Survey step does not stop requests to DOWN lanes (#2561)"
grep -Fq "escalate a \`MAINTAINER-ONLY\` one" <<<"${survey_section}" ||
  fail "Survey step does not escalate MAINTAINER-ONLY lanes (#2561)"
grep -Fq "exit \`2\` as UNKNOWN, never" <<<"${survey_section}" ||
  fail "Survey step may read an incomplete lane-health read as healthy (#2561)"
grep -Fq 'Local review round* still needs the direct per-PR check' <<<"${survey_section}" ||
  fail "Survey step may let lane health replace the per-PR Local review round check (#2561)"
grep -Fq 'Direct current-PR artifact reads remain mandatory before fallback' "${constitution}" ||
  fail "constitution fallback omits direct current-PR artifact reads (#3733)"
grep -Fq "Zero review-output on all three surfaces is \`not-requested\`, not \`none\`" "${surveyor}" ||
  fail "surveyor may still emit none(…0…) for the never-requested state (#2244)"
# That state tells the surveyor to emit a LANE-SIGNAL row, so the lane and reason enums must admit
# one. The grammar is written out twice, and BOTH sites are asserted: a producer without its schema
# means the outage is never reported at all, which is the failure this change exists to prevent.
# shellcheck disable=SC2016
[ "$(grep -Fc 'lane_signal=<coderabbit|codex|bugbot>:<rate-limit|usage-limit|error>' "${surveyor}")" -eq 2 ] ||
  fail "surveyor's LANE-SIGNAL grammar does not admit a bugbot usage-limit row at both definition sites"
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Eq '^\|[[:blank:]]+`conclusion`[[:blank:]]+\|[[:blank:]]+`output\.title`[[:blank:]]+\|' "${constitution}" ||
  fail "constitution does not name the field that separates Bugbot's two neutral states"
grep -Fq 'Bugbot run failed' "${constitution}" ||
  fail "constitution does not name the marker that identifies a Bugbot run which never happened"
grep -Fq 'usage limit reached' "${constitution}" ||
  fail "constitution does not name the comment that identifies an exhausted Bugbot spend limit"
grep -Fq 'not retryable' "${constitution}" ||
  fail "constitution may send a run retrying a Bugbot usage limit that only the maintainer can lift"
grep -Fq 'AUTOMATION-OWNED (SELF-PROGRESSING)' "${surveyor}" ||
  fail "surveyor cannot represent a dependency-bot PR that is positively self-progressing"
# #2365 — instrument GraphQL/core remaining at survey start+end before any optimisation. Without
# the budget line a tick that starts exhausted discovers blindness only through failed commands
# (and `gh pr checks` exits 1, indistinguishable from red CI). Pin the probe, the digest shape,
# and the EXHAUSTED_AT_START annotation so a later edit cannot silently drop attribution.
# shellcheck disable=SC2016
# #2501 — GraphQL must be sampled IN-QUERY. Measured 2026-09-15 at the same moment, `gh api
# rate_limit` reported GraphQL used=0 while `rateLimit` inside a query reported used=1182: the REST
# endpoint reads another pool, so a budget line built from it can never show exhaustion coming.
grep -Fq "gh api graphql -f query='query { rateLimit { remaining limit resetAt } }'" "${surveyor}" ||
  fail "surveyor does not sample the GraphQL budget in-query at survey start/end (#2501)"
grep -Fq 'gh api rate_limit --jq .resources.core' "${surveyor}" ||
  fail "surveyor does not sample the REST core budget at survey start/end"
if grep -Fq '.resources.graphql' "${surveyor}"; then
  fail "surveyor reads the GraphQL budget from gh api rate_limit, a different pool from the one its GraphQL calls spend (#2501)"
fi
grep -Fq 'budget: graphql=<start_remaining>→<end_remaining>/<limit> · core=<start_remaining>→<end_remaining>/<limit>' "${surveyor}" ||
  fail "surveyor digest template is missing the fixed-shape budget line"
grep -Fq 'EXHAUSTED_AT_START' "${surveyor}" ||
  fail "surveyor has no EXHAUSTED_AT_START marker for a tick that opens with graphql.remaining=0"
grep -Fq "Always emit the \`budget:\` line" "${surveyor}" ||
  fail "surveyor digest rules do not require the budget line on every digest"
grep -Fq 'renovate[bot]' "${surveyor}" ||
  fail "surveyor does not bind conditional handling to the exact Renovate identity"
grep -Fq 'dependabot[bot]' "${surveyor}" ||
  fail "surveyor does not bind conditional handling to the exact Dependabot identity"
grep -Fq "\`autoMergeRequest\`" "${surveyor}" ||
  fail "surveyor cannot prove whether dependency automation armed the exact head"
grep -Fq "An unreadable join is \`QUERY-UNKNOWN\`, never self-progressing" "${surveyor}" ||
  fail "surveyor fails open when dependency-PR liveness cannot be read"
grep -Fq 'PR into the ordinary deepening shard and report its full pentad' "${surveyor}" ||
  fail "surveyor does not deepen a dependency PR that cannot finish autonomously"
# Issue-side automation ownership (#2349): Renovate's Dependency Dashboard is an open issue by
# design and will head oldest-first forever unless the surveyor excludes exact author identities
# the same way it already does for dependency PRs. Match author only — never title/labels/age.
grep -Fq 'Short-circuit dependency-automation ISSUES' "${surveyor}" ||
  fail "surveyor does not short-circuit dependency-automation issues as no-action"
grep -Fq 'Exclude them from every oldest-actionable' "${surveyor}" ||
  fail "surveyor may still rank a Renovate Dependency Dashboard as oldest-actionable"
grep -Fq 'platform#313' "${surveyor}" ||
  fail "surveyor does not pin the live Dependency Dashboard counter-example"
grep -Fq 'Never select, triage-as-work, or close' "${surveyor}" ||
  fail "surveyor may still close or triage an automation-authored issue"
grep -Fq 'author,labels,updatedAt,url,assignees' "${surveyor}" ||
  fail "surveyor open-issue search omits author, so the issue-side filter cannot run"
grep -Fq 'Drop issues authored by the exact dependency-' "${surveyor}" ||
  fail "surveyor type sweeps may still rank automation-authored issues"
grep -Fq "Drop any row whose \`.user.login\`" "${surveyor}" ||
  fail "surveyor repository-scoped residual omits the author field the issue-side filter needs"
grep -Fq 'Scope every sweep AT RETRIEVAL' "${surveyor}" ||
  fail "surveyor compatibility overlay can enumerate out-of-scope repositories before filtering"
grep -Fq 'AN UNRECOVERABLY TRUNCATED OPERAND IS A MANDATORY-QUERY FAILURE' "${surveyor}" ||
  fail "surveyor compatibility overlay can derive an untyped residual from a capped operand"
grep -Fq 'Withhold only the AFFECTED repository' "${surveyor}" ||
  fail "surveyor compatibility overlay can suppress every repository over one capped residual"
grep -Fq 'UNTYPED-RESIDUAL-UNAVAILABLE — <repo>' "${surveyor}" ||
  fail "surveyor digest cannot name the repository-scoped unavailable residual"
grep -Fq 'residual withheld (others unaffected); never changes nothing_on_fire' "${surveyor}" ||
  fail "a cut-off issue search may still report a fire that does not exist (#5780)"
grep -Fq 'Repository-scoped untyped residual parity' "${surveyor_diff}" ||
  fail "surveyor parity checklist omits scoped residual and truncation parity"
# Pin every spelling of the identity on BOTH surfaces, and pin the author-only prohibition itself:
# without these a later edit could drop one identity, or re-admit title/label/age matching, while
# the descriptive prose still reads correct and every other assertion still passes.
for identity in 'renovate[bot]' 'dependabot[bot]' 'app/renovate' 'app/dependabot'; do
  grep -Fq "${identity}" "${surveyor}" ||
    fail "surveyor omits automation identity: ${identity}"
  grep -Fq "${identity}" "${constitution}" ||
    fail "constitution omits automation identity: ${identity}"
done
grep -Fq 'Match **author login only** — never the title' "${surveyor}" ||
  fail "surveyor does not enforce exact author-only matching"
grep -Fq 'labels, or age' "${surveyor}" ||
  fail "surveyor does not prohibit label/age matching"
grep -Fq 'Dependency-automation issues remain' "${constitution}" ||
  fail "constitution does not preserve the automation-owned issue carve-out"
grep -Fq 'never select, triage-as-work, edit, or close an issue authored' "${constitution}" ||
  fail "constitution may still let agents close a Renovate Dependency Dashboard"
# The skip list in *Drain oldest-first* is a CLOSED set: "skip ONLY when one of these is true".
# A carve-out that forbids selecting an automation-authored issue without adding it to that set
# leaves the contract self-contradictory — told to claim the oldest issue and forbidden to work it.
# Pin the exclusion in BOTH normative selection surfaces, and pin the author-vs-label distinction
# that keeps it from colliding with "an `automation` label is NOT a valid skip reason".
grep -Fq 'authored by an exact dependency-automation identity' "${constitution}" ||
  fail "constitution skip list omits the automation-author exclusion (f)"
grep -Fq 'never actionable at all' "${constitution}" ||
  fail "constitution does not state that an automation-authored issue is never actionable"
grep -Fq "keys on the AUTHOR, never the \`automation\` label" "${constitution}" ||
  fail "constitution does not separate the automation AUTHOR exclusion from the automation LABEL non-reason"
grep -Fq 'authored by an exact dependency-automation identity' "${maintenance_skill}" ||
  fail "run loop's select step omits the automation-author exclusion"
grep -Fq 'never actionable at all' "${maintenance_skill}" ||
  fail "run loop does not state that an automation-authored issue is never actionable"
# product-engineering re-enumerates the same closed skip set, so it drifts into the identical
# contradiction unless (f) is stated there too. (The other files that mention oldest-actionable
# merely defer to the contract and enumerate nothing, so they need no copy.)
grep -Fq 'authored by an exact dependency-automation' "${product_engineering_skill}" ||
  fail "advance playbook's skip set omits the automation-author exclusion (f)"
grep -Fq 'never actionable at all' "${product_engineering_skill}" ||
  fail "advance playbook does not state that an automation-authored issue is never actionable"
# Board coverage (#2326): a single unpaginated page counted 237 while totalCount was 4487.
# The digest must carry an explicit measured|unknown grammar, forbid emitting a count from one
# page, and prefer unknown under budget pressure — otherwise every survey re-improvises the metric
# and a truncated census looks complete.
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq 'board_coverage=<measured:' "${surveyor}" ||
  fail "surveyor digest has no board_coverage measured|unknown grammar"
grep -Fq 'never emit a count from a single page' "${surveyor}" ||
  fail "surveyor may still emit a board-coverage count from a single-page read"
grep -Fq 'board_coverage=unknown' "${surveyor}" ||
  fail "surveyor has no unknown token for a truncated or budget-limited board census"
# shellcheck disable=SC2016
grep -Fq 'prefer `unknown` over a partial number' "${surveyor}" ||
  fail "surveyor does not prefer unknown over a partial board-coverage number under budget pressure"
# The phrase assertions above all pass while the digest row template is absent, so pin the concrete
# BOARD-COVERAGE line and both sides of the ratio. Coverage is a fraction: a complete numerator over
# a truncated denominator still reports a fake census, and it fails in the direction that HIDES gaps.
grep -Fq 'BOARD-COVERAGE — `board_coverage=<measured: open_public=<n> on_board=<m> status_less=<k>' "${surveyor}" ||
  fail "surveyor digest has no concrete BOARD-COVERAGE row template"
# The REST field read returns each single-select option's `name` as an object `{html,raw}`. Dispatches
# that extended the Status-id read to option names joined `.name` and died on jq's
# `cannot add: string ("") and object` — 13 of 110 surveyor dispatches, 2026-10-17 → 10-19.
# Scoped to the Status field-id step, where the read is prescribed: the same phrase elsewhere must not
# satisfy it. A missing step boundary fails closed, because an empty extraction would hide removal.
# shellcheck disable=SC2016
status_step_rc=0
awk '
  index($0, "**1. The Status field id:**") { in_step = 1; seen_start = 1; next }
  index($0, "**2. The items census**") { if (in_step) seen_end = 1; in_step = 0 }
  in_step && index($0, "read `.name.raw`") { found = 1 }
  END { if (!seen_start || !seen_end) exit 2; exit found ? 0 : 1 }
' "${surveyor}" || status_step_rc=$?
case "${status_step_rc}" in
0) ;;
1) fail "surveyor Status field-id step does not say a REST option name is an object read as .name.raw" ;;
*) fail "surveyor Status field-id step boundaries not found — cannot check the .name.raw rule" ;;
esac
# An org-wide PR search that also asks for merge state or checks often comes back as an HTML page
# (`invalid character '<'`): 38 of the surveyor's 57 such calls failed, 2026-10-16 → 10-22, after the
# same rule landed only in the PR-readiness guide, which the surveyor never reads (monorepo#4492).
# Scoped to the paragraph that tells the surveyor to read heavy fields one PR at a time; a missing
# boundary fails closed, and a control proves the check fails once the rule is removed.
# shellcheck disable=SC2016
heavy_rule='**Never put merge state, checks, `mergeable`, threads or commits in an org-wide search:**'
heavy_rule_rc() {
  awk -v rule="${heavy_rule}" '
    index($0, "Enumerate **every open PR") { in_par = 1; seen_start = 1 }
    index($0, "**Deepening is both shard-bounded and budgeted") { if (in_par) seen_end = 1; in_par = 0 }
    in_par { text = text " " $0 }
    END {
      if (!seen_start || !seen_end) exit 2
      gsub(/[[:space:]]+/, " ", text)
      exit (index(text, rule) && index(text, "HTML page") && index(text, "monorepo#4492")) ? 0 : 1
    }
  ' "$1"
}
heavy_rc=0
heavy_rule_rc "${surveyor}" || heavy_rc=$?
case "${heavy_rc}" in
0) ;;
1) fail "surveyor PR-enumeration paragraph does not forbid heavy fields in an org-wide search (monorepo#4492)" ;;
*) fail "surveyor PR-enumeration paragraph boundaries not found — cannot check the org-wide search rule" ;;
esac
heavy_mutant="$(mktemp)"
awk '{ sub(/\*\*Never put merge state, checks,/, "Put merge state, checks,") } { print }' "${surveyor}" >"${heavy_mutant}"
heavy_mut_rc=0
heavy_rule_rc "${heavy_mutant}" || heavy_mut_rc=$?
rm -f "${heavy_mutant}"
[ "${heavy_mut_rc}" -eq 1 ] ||
  fail "control: the org-wide search rule check did not report a removed rule as missing (rc ${heavy_mut_rc})"
# shellcheck disable=SC2016
grep -Fq 'never a single-page `.length`' "${surveyor}" ||
  fail "surveyor BOARD-COVERAGE row does not forbid a single-page length as the board census"
# Numerator: `on_board` has exactly ONE source. Measured 2026-08-16 in the same minute, the REST
# read returned 618 while `items(first:1){totalCount}` returned 5282 against an open_public of 616 —
# because totalCount counts every item ever added (closed issues, PRs, drafts), a different
# population. Offering the two as interchangeable emits ~857% coverage, which hides gaps rather than
# revealing them, and totalCount carries no field data so status_less is unobtainable from it.
grep -Fq 'items(first:1){totalCount}' "${surveyor}" ||
  fail "surveyor does not name the totalCount shape it must warn about"
grep -Fq 'must never fill' "${surveyor}" ||
  fail "surveyor does not forbid totalCount as the on_board source"
# The prescription must not offer them as substitutes. Keyed on the retired "pick ONE" framing.
if grep -Fq 'pick ONE; both are complete' "${surveyor}"; then
  fail "surveyor still offers totalCount and the REST read as interchangeable on_board sources"
fi
# Forbidding totalCount in the prescription is not enough while another sentence still ACCEPTS it.
# Two places named totalCount as a legitimating mechanism for the numerator: the fail-closed bullet
# ("a read that does not use totalCount/--paginate is unknown" => one that DOES is measured) and the
# digest row template ("measured: only after a paginated/totalCount census"). The row template is
# the normative output grammar, so that one alone would re-admit the 8.6x overstatement.
if grep -Fq "does not use \`totalCount\` / \`--paginate\`" "${surveyor}"; then
  fail "surveyor fail-closed bullet still treats a totalCount read as escaping unknown:single-page-read"
fi
if grep -Fq "paginated/\`totalCount\` census" "${surveyor}"; then
  fail "surveyor BOARD-COVERAGE row still admits a totalCount census as measured:"
fi
# Denominator: measured 2026-08-14, `gh search issues` returned 30 against a true 593 (default
# --limit 30, and its --json emits item rows, never search metadata). Require the total_count
# metadata path with an explicit public filter, and a fail-closed token when it cannot be obtained.
# Keyed on `total_count`, not on `search/issues` — that path already appears in the issue-type
# sweep above, so an assertion on it would pass with the whole denominator fix removed.
grep -Fq 'total_count' "${surveyor}" ||
  fail "surveyor does not take the open-public denominator from Search API metadata"
grep -Fq 'incomplete_results' "${surveyor}" ||
  fail "surveyor does not fail closed on an incomplete Search denominator response"
grep -Fq 'is:public archived:false' "${surveyor}" ||
  fail "surveyor open-public denominator lacks an explicit public/non-archived filter"
grep -Fq 'board_coverage=unknown:incomplete-denominator' "${surveyor}" ||
  fail "surveyor has no unknown token for a truncated or incomplete open-public denominator"
# Negative: the default-limited row-listing command must not be PRESCRIBED as the denominator.
# Keyed on the prescription shape (the flag run), so the prose that warns about `gh search issues`
# is not itself a failure.
if grep -Fq 'gh search issues --owner devantler-tech --state open --archived=false' "${surveyor}"; then
  fail "surveyor still prescribes the default-limited gh search issues row set as the denominator"
fi
# The open-issue census exceeds any single search cap on every run (monorepo#3357), so it must be
# read per in-scope repository and reconciled with the org total, never as one capped org-wide call.
grep -Fq 'gh search issues --repo devantler-tech/<repo> --state open --limit 300' "${surveyor}" ||
  fail "surveyor does not read the open-issue census per repository, so it truncates on every run"
grep -Fq 'Reconcile the merged rows with the org' "${surveyor}" ||
  fail "surveyor does not reconcile the per-repository issue census with the org total_count"
# The org total must count issues only: without is:issue every open PR inflates it, so the
# reconcile would report a complete census as truncated on every run.
grep -Fq "gh api -X GET search/issues -f q='org:devantler-tech is:issue is:open archived:false' -f per_page=1" "${surveyor}" ||
  fail "surveyor names no metadata read for the org issue total, or does not restrict it to open, non-archived issues"
# gh search issues --json returns rows only, so the total must come from the Search API metadata, and a
# read that fails or reports incomplete_results must never reconcile into a complete census.
grep -Fq "so does a failed read or \`incomplete_results: true\`." "${surveyor}" ||
  fail "surveyor does not report a truncated issue census when the org total read fails or is incomplete"
# Both truncation triggers must produce the row: a repository at the cap, and a total that still
# disagrees after the re-read. Checking only that the row exists leaves either trigger free to vanish.
grep -Fq "exactly 300, or a total still unequal, emits \`DISCOVERY-TRUNCATED (issues, 300 cap)\` naming it" "${surveyor}" ||
  fail "surveyor does not report a truncated issue census for a capped repository or an unreconciled total"
if grep -Fq 'gh search issues --owner devantler-tech --archived=false --state open --limit 300' "${surveyor}"; then
  fail "surveyor still prescribes one capped org-wide open-issue call, which truncates on every run"
fi
# The assertions above only prove the valid forms are PRESENT. A document carrying the valid template
# AND a bare numeric row would satisfy every one of them, so bound the output shape from both ends:
# exactly one digest row, and no board_coverage form outside the measured|unknown grammar.
board_coverage_rows="$(grep -c '^- BOARD-COVERAGE' "${surveyor}" || true)"
[ "${board_coverage_rows}" = "1" ] ||
  fail "surveyor must carry exactly one BOARD-COVERAGE digest row (found ${board_coverage_rows})"
if grep -nE 'board_coverage=<?[0-9]|board_coverage=<n>' "${surveyor}"; then
  fail "surveyor prescribes a bare numeric board_coverage row outside the measured|unknown grammar"
fi
# Numerator and denominator must describe the SAME population. The denominator is pinned to
# `is:public archived:false` above, so an unfiltered items census counts board items from private and
# archived repositories that no denominator can contain. Measured 2026-08-16 with the prescribed
# commands: unfiltered on_board 621 vs open_public 619, the excess being exactly 2 open issues still
# boarded from the archived `reusable-workflows` repo — a 100.3% coverage, impossible for a fraction
# and wrong in the gap-HIDING direction. The private half is 0 today but reachable by design, since
# boarding a private repo's issue is a maintainer decision.
grep -Fq '.content.repository.private == false' "${surveyor}" ||
  fail "surveyor on_board census does not exclude private-repo items the denominator cannot contain"
grep -Fq '.content.repository.archived == false' "${surveyor}" ||
  fail "surveyor on_board census does not exclude archived-repo items the denominator cannot contain"
# The census must be runnable under the read-only forge guard (monorepo#2943). The guard refuses a
# shell capture (`x=$(gh api …)`) and a `;`-chained `set -o pipefail` line, so the census is two plain
# reads and the surveyor applies every guard itself. Anchored to the COMMAND form: prose in the same
# section names the refused capture in backticks, and prose never begins a line with it.
if grep -Eq '^ *[A-Za-z_][A-Za-z0-9_]*=\$\(gh api "orgs/devantler-tech/projectsV2/5/' "${surveyor}"; then
  fail "surveyor board-coverage census captures a read in a command substitution the forge guard refuses"
fi
grep -Eq '^ *gh api "orgs/devantler-tech/projectsV2/5/fields\?per_page=100" --jq ' "${surveyor}" ||
  fail "surveyor board-coverage census does not look up the Status field id as a plain read"
# Error propagation: `gh api --paginate` that dies partway still prints the pages it already fetched.
# Emitting one aggregate line per page and reading gh's OWN exit status (no pipe) is what makes a
# half-walked census detectable; the surveyor must then discard the printed lines, not sum them.
grep -Eq '^ *gh api --paginate "orgs/devantler-tech/projectsV2/5/items\?per_page=100&q=is:open&fields=<status-field-id>" --jq ' "${surveyor}" ||
  fail "surveyor items census is not a plain paginated read, so its exit status may not be the read's"
# shellcheck disable=SC2016 # literal jq string interpolation, not a shell expansion
grep -Fq '"page on_board=\(length) status_less=' "${surveyor}" ||
  fail "surveyor items census does not emit one aggregate line per page to sum"
grep -Fq 'board_coverage=unknown:items-census-failed`, **whatever lines were' "${surveyor}" ||
  fail "surveyor does not discard the lines a failed paginated census already printed"
grep -Fq 'board_coverage=unknown:status-field-not-found' "${surveyor}" ||
  fail "surveyor does not reject an empty Status field id before computing status_less"
# Empty payload: an all-zero sum is not a measured 0% — project 5 is never empty. Against a live
# open_public of 621 a zero row fails in the gap-INVENTING direction: it sends the orchestrator into
# a full backfill against an already-complete board.
grep -Fq "A summed \`on_board\` of **0** → emit \`board_coverage=unknown:empty-payload\`" "${surveyor}" ||
  fail "surveyor board-coverage census does not fail closed on a zero on_board, so an empty payload reports a measured 0%"
# EXECUTE the items census filter on one fixture page rather than trusting its wording: an issue with
# a Status and three without one (one has no `fields` key at all, and one has the `value: null` the live
# API returns for an unset field) count; a pull request, an archived
# repository's issue and a private repository's issue do not. A filter that stopped excluding one of
# them, or miscounted status-less items, would change the page line.
_board_line="$(grep -F 'gh api --paginate "orgs/devantler-tech/projectsV2/5/items?per_page=100&q=is:open&fields=<status-field-id>" --jq' "${surveyor}" | head -1)"
_board_filter="${_board_line#*--jq \'}"
_board_filter="${_board_filter%\'*}"
[ -n "${_board_line}" ] && [ "${_board_filter}" != "${_board_line}" ] ||
  fail "could not extract the board items census jq filter (monorepo#2943)"
_board_page='[
  {"content_type":"Issue","archived_at":null,"content":{"repository":{"private":false,"archived":false}},"fields":[{"name":"Status","value":{"name":"Backlog"}}]},
  {"content_type":"Issue","archived_at":null,"content":{"repository":{"private":false,"archived":false}},"fields":[]},
  {"content_type":"Issue","archived_at":null,"content":{"repository":{"private":false,"archived":false}},"fields":[{"name":"Status","value":null}]},
  {"content_type":"Issue","archived_at":null,"content":{"repository":{"private":false,"archived":false}}},
  {"content_type":"PullRequest","archived_at":null,"content":{"repository":{"private":false,"archived":false}},"fields":[]},
  {"content_type":"Issue","archived_at":null,"content":{"repository":{"private":false,"archived":true}},"fields":[]},
  {"content_type":"Issue","archived_at":null,"content":{"repository":{"private":true,"archived":false}},"fields":[]}
]'
_board_out="$(jq -r "${_board_filter}" <<<"${_board_page}" 2>&1)" ||
  fail "the board items census filter aborts on a fixture page: ${_board_out} (monorepo#2943)"
[ "${_board_out}" = 'page on_board=4 status_less=3' ] ||
  fail "the board items census filter miscounts a page: got '${_board_out}', want 'page on_board=4 status_less=3' (monorepo#2943)"
grep -Fq 'dependency-automation PR that lacks positive self-progressing evidence' "${maintenance_skill}" ||
  fail "portfolio-maintenance skill does not intervene when dependency automation cannot finish its PR"
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq '`agent-plugins` updater PRs require semantic review' "${maintenance_skill}" ||
  fail "portfolio-maintenance skill can still exempt marketplace instruction updates from review"
grep -Fq 'convert it to draft before the first adaptation push' "${maintenance_skill}" ||
  fail "portfolio-maintenance skill does not draft-fence dependency-PR adaptations"
# That the survey loads the hardened local overlay is pinned by round 19 (monorepo#3526).
if grep -Fq '**Do not load** the local reference copy' "${maintenance_skill}"; then
  fail "run loop forbids the compatibility overlay even though plugin digest parity is not proven"
fi
grep -Fq 'when one cannot finish autonomously' "${monorepo_skill}" ||
  fail "monorepo product card does not make stalled dependency PRs agent work"
grep -Fq 'when they cannot finish autonomously' "${product_engineering_skill}" ||
  fail "product-engineering skill does not make stalled dependency PRs agent work"
grep -Fq 'intervene when dependency automation cannot finish its PR' "${agent_skills_card}" ||
  fail "agent-plugins product card does not make stalled dependency PRs agent work"
grep -Fq 'never spend a review lane on exit-0 exemptions' "${agent_skills_card}" ||
  fail "agent-plugins product card does not preserve the narrow no-review path"
grep -Fq 'classifier exits 3' "${agent_skills_card}" ||
  fail "agent-plugins product card does not require semantic review for marketplace updates"
grep -Fq 'dependency-bot PRs that cannot finish autonomously' "${ksail_card}" ||
  fail "KSail product card does not make stalled dependency PRs agent work"
grep -Fq 'Dependency automation is first-responder, not sole owner' "${constitution}" ||
  fail "constitution does not preserve automation's first attempt before agent intervention"
if grep -Fq 'Bundle Dependabot/Renovate PRs' "${monorepo_skill}"; then
  fail "monorepo product card still tells agents to bundle dependency PRs"
fi

# Run one fixture through BOTH input shapes and require the same verdict. The stdin form
# (`--input -`) is the only one the read-only surveyor guard admits (monorepo#3123), so every
# positional fixture below doubles as a stdin fixture: a divergence would mean the surveyor and
# a hand-run classification disagree about the same PR. Strings that are not JSON stay strings,
# so an invalid positional payload is an equally invalid stdin payload. Wrong-arity fixtures have
# no stdin equivalent and run positionally only.
classifier_rc() {
  local name="$1"
  shift
  local rc stdin_rc payload
  if "${classifier}" "$@"; then rc=0; else rc=$?; fi
  if [[ "$#" -eq 7 || "$#" -eq 8 ]]; then
    payload="$(jq -nc \
      --arg repo "$1" --arg author "$2" --arg head_ref "$3" --arg title "$4" \
      --arg head_oid "$5" --arg files "$6" --arg commits "$7" --arg owners "${8-}" '
      {repo: $repo, author: $author, head_ref: $head_ref, title: $title, head_oid: $head_oid,
       files: ($files | try fromjson catch $files),
       commits: ($commits | try fromjson catch $commits)}
      + (if $owners == "" then {} else {skill_owners: ($owners | try fromjson catch $owners)} end)')" ||
      fail "could not build stdin payload for fixture: ${name}"
    if "${classifier}" --input - <<<"${payload}"; then stdin_rc=0; else stdin_rc=$?; fi
    [[ "${stdin_rc}" -eq "${rc}" ]] ||
      fail "classifier --input - disagrees with the positional form for ${name}: ${stdin_rc} vs ${rc}"
  fi
  return "${rc}"
}

expect_exempt() {
  local name="$1"
  shift
  classifier_rc "${name}" "$@" || fail "expected exemption: ${name}"
}

expect_review_gated() {
  local name="$1"
  shift
  local rc
  if classifier_rc "${name}" "$@"; then
    fail "unexpected exemption: ${name}"
  else
    rc=$?
  fi
  [[ "${rc}" -eq 1 ]] || fail "classifier errored for review-gated fixture: ${name}"
}

expect_review_required() {
  local name="$1"
  shift
  local rc
  if classifier_rc "${name}" "$@"; then
    fail "unexpected no-review exemption: ${name}"
  else
    rc=$?
  fi
  [[ "${rc}" -eq 3 ]] ||
    fail "classifier did not return trusted review-required state for ${name}: exit ${rc}"
}

expect_not_release_exempt() {
  local name="$1"
  shift
  local rc
  if classifier_rc "${name}" "$@"; then
    fail "unexpected release-bot exemption: ${name}"
  else
    rc=$?
  fi
  [[ "${rc}" -eq 1 ]] || fail "classifier errored for non-release fixture: ${name}"
}

expect_classifier_error() {
  local name="$1"
  shift
  local rc
  if classifier_rc "${name}" "$@"; then
    fail "unexpected exemption: ${name}"
  else
    rc=$?
  fi
  [[ "${rc}" -eq 2 ]] || fail "classifier did not fail closed for invalid fixture: ${name}"
}

# Every commit the surveyor normalizes carries the author/committer date pair, and the schema
# requires both (#2291). A commit created in one operation has the same timestamp in each, so that
# is the default here.
with_commit_dates() {
  jq -c 'map(
    .author_date = (.author_date // "2026-07-18T09:14:22Z")
    | .committer_date = (.committer_date // .author_date)
  )'
}

# Historical signed shape from devantler-tech/ksail#7249. KSail#7248 retired this publisher;
# even the formerly exact branch, files and GitHub-signed identity must stay review-gated (#4523).
ksail_head="db7284e781375d8c68a20824977aad788b6a7fa2"
ksail_files='[".claude-plugin/marketplace.json",".github/plugin/marketplace.json","copilot-plugin/.claude-plugin/plugin.json","copilot-plugin/plugin.json"]'
ksail_commits="$(jq -cn --arg head "${ksail_head}" '[{
  sha: $head,
  author_login: "botantler-1[bot]",
  author_name: "botantler-1[bot]",
  author_email: "185060876+botantler-1[bot]@users.noreply.github.com",
  author_date: "2026-09-24T03:08:12Z",
  committer_login: "web-flow",
  committer_name: "GitHub",
  committer_email: "noreply@github.com",
  committer_date: "2026-09-24T03:08:12Z",
  message: "chore(copilot-plugin): release v7.192.11",
  verified: true
}]')"

# The tap bumps its own Casks (homebrew-tap#2568): its hourly `bump-casks` workflow opens one PR per
# outdated Cask from `bump-<cask>-<version>`, titled `chore(cask): update <cask> to v<version>`,
# under the org App's token, and writes ONE commit through the contents API whose message is the
# title. GitHub signs that commit, so it carries `verified: true`. The survey's commit read reports
# `parents`; a non-merge commit has one.
tap_bump_head="5f0c1e2d3b4a59687766554433221100ffeeddcc"
tap_bump_base="2b1a0f9e8d7c6b5a49382716051f2e3d4c5b6a79"
# tap_bump_commits <cask> <version> — the workflow's one commit for that bump, ending at the head.
tap_bump_commits() {
  jq -cn --arg head "${tap_bump_head}" --arg base "${tap_bump_base}" \
    --arg m "chore(cask): update $1 to v$2" '[{
    sha: $head,
    author_login: "botantler-1[bot]",
    author_name: "botantler-1[bot]",
    author_email: "185060876+botantler-1[bot]@users.noreply.github.com",
    committer_login: "web-flow",
    committer_name: "GitHub",
    committer_email: "noreply@github.com",
    message: $m,
    verified: true,
    parents: [$base]
  }]' | with_commit_dates
}
ksail_bump_commits="$(tap_bump_commits ksail 7.213.44)"
ksail_bump_args=(homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail to v7.213.44"
  "${tap_bump_head}")

platform_head="1111111111111111111111111111111111111111"
platform_commits="$(jq -cn --arg head "${platform_head}" '[{
  sha: $head,
  author_login: "renovate[bot]",
  author_name: "renovate[bot]",
  author_email: "29139614+renovate[bot]@users.noreply.github.com",
  committer_login: "web-flow",
  committer_name: "GitHub",
  committer_email: "noreply@github.com",
  message: "chore(deps): update dependency devantler-tech/ksail to v7.172.1"
}]' | with_commit_dates)"

agent_plugins_skills_head="e9cf0d8f34ef5e235d11b5141d71bb067d96538d"
agent_plugins_skills_files='["plugins/github/skills/gh-stack/SKILL.md","plugins/gitops-kubernetes/skills/gitops-knowledge/SKILL.md"]'
agent_plugins_skills_commits="$(jq -cn --arg head "${agent_plugins_skills_head}" '[{
  sha: $head,
  author_login: "devantler",
  author_name: "devantler",
  author_email: "26203420+devantler@users.noreply.github.com",
  committer_login: "github-actions[bot]",
  committer_name: "github-actions[bot]",
  committer_email: "41898282+github-actions[bot]@users.noreply.github.com",
  message: "chore(deps): update agent skills"
}]' | with_commit_dates)"

agent_plugins_versioned_head="b6e8caf3166e0693ddae7159cd88783386af0b75"
# Since agent-plugins#709 the marketplace is `.claude-plugin/marketplace.json` alone and each plugin's
# Claude manifest is the nested `.claude-plugin/plugin.json`; the second manifest set is gone.
agent_plugins_versioned_files='[".claude-plugin/marketplace.json","plugins/github/.claude-plugin/plugin.json","plugins/github/skills/gh-stack/SKILL.md"]'
agent_plugins_versioned_commits="$(jq -cn --arg head "${agent_plugins_versioned_head}" '[
  {
    sha: "af32046fa35e4c954f31ca6ba19d4a0659418af7",
    author_login: "devantler",
    author_name: "devantler",
    author_email: "26203420+devantler@users.noreply.github.com",
    committer_login: "github-actions[bot]",
    committer_name: "github-actions[bot]",
    committer_email: "41898282+github-actions[bot]@users.noreply.github.com",
    message: "chore(deps): update agent skills"
  },
  {
    sha: $head,
    author_login: "github-actions[bot]",
    author_name: "github-actions[bot]",
    author_email: "41898282+github-actions[bot]@users.noreply.github.com",
    committer_login: "github-actions[bot]",
    committer_name: "github-actions[bot]",
    committer_email: "41898282+github-actions[bot]@users.noreply.github.com",
    message: "chore(deps): bump versions of changed plugins"
  }
]' | with_commit_dates)"

multi_agent_skills_head="6666666666666666666666666666666666666666"
multi_agent_skills_commits="$(jq -cn --arg head "${multi_agent_skills_head}" '[
  {
    sha: "7777777777777777777777777777777777777777",
    author_login: "devantler",
    author_name: "devantler",
    author_email: "26203420+devantler@users.noreply.github.com",
    committer_login: "github-actions[bot]",
    committer_name: "github-actions[bot]",
    committer_email: "41898282+github-actions[bot]@users.noreply.github.com",
    message: "chore(deps): update agent skills"
  },
  {
    sha: $head,
    author_login: "github-merge-queue[bot]",
    author_name: "github-merge-queue",
    author_email: "118344674+github-merge-queue@users.noreply.github.com",
    committer_login: "github-actions[bot]",
    committer_name: "github-actions[bot]",
    committer_email: "41898282+github-actions[bot]@users.noreply.github.com",
    message: "chore(deps): update agent skills"
  }
]' | with_commit_dates)"

platform_skills_head="d668b9d0f52c22473abc75a7d7457505e3624cc6"
platform_skills_files='[".agents/skills/gitops-cluster-debug/SKILL.md",".agents/skills/gitops-knowledge/SKILL.md"]'
platform_skills_commits="$(jq -cn --arg head "${platform_skills_head}" '[{
  sha: $head,
  author_login: "github-merge-queue[bot]",
  author_name: "github-merge-queue",
  author_email: "118344674+github-merge-queue@users.noreply.github.com",
  committer_login: "github-actions[bot]",
  committer_name: "github-actions[bot]",
  committer_email: "41898282+github-actions[bot]@users.noreply.github.com",
  message: "chore(deps): update agent skills"
}]' | with_commit_dates)"

ksail_skills_head="fdffbf83c8c0c1cc01050dc3d5c79ab18c3a45b4"
ksail_skills_files='[".agents/skills/gh-stack/SKILL.md"]'
ksail_skills_commits="$(jq -cn --arg head "${ksail_skills_head}" '[{
  sha: $head,
  author_login: "github-merge-queue[bot]",
  author_name: "github-merge-queue",
  author_email: "118344674+github-merge-queue@users.noreply.github.com",
  committer_login: "github-actions[bot]",
  committer_name: "github-actions[bot]",
  committer_email: "41898282+github-actions[bot]@users.noreply.github.com",
  message: "chore(deps): update agent skills"
}]' | with_commit_dates)"

adapted_agent_skills_head="5555555555555555555555555555555555555555"
adapted_agent_skills_commits="$(jq -c --arg head "${adapted_agent_skills_head}" '. + [{
  sha: $head,
  author_login: "devantler",
  author_name: "Nikolai Emil Damm",
  author_email: "26203420+devantler@users.noreply.github.com",
  committer_login: "devantler",
  committer_name: "Nikolai Emil Damm",
  committer_email: "26203420+devantler@users.noreply.github.com",
  message: "fix: adapt generated skill update"
}]' <<<"${agent_plugins_skills_commits}" | with_commit_dates)"

adapted_ksail_head="2222222222222222222222222222222222222222"
adapted_ksail_commits="$(jq -c --arg head "${adapted_ksail_head}" '. + [{
  sha: $head,
  author_login: "devantler",
  author_name: "Nikolai Emil Damm",
  author_email: "26203420+devantler@users.noreply.github.com",
  committer_login: "devantler",
  committer_name: "Nikolai Emil Damm",
  committer_email: "26203420+devantler@users.noreply.github.com",
  message: "fix: adapt generated release"
}]' <<<"${ksail_commits}" | with_commit_dates)"

ksail_args=("ksail" "app/botantler-1" "chore/copilot-plugin-v7.192.11"
  "chore(copilot-plugin): release v7.192.11" "${ksail_head}" "${ksail_files}")

expect_not_release_exempt \
  "retired KSail programmed plugin release remains untrusted" \
  "ksail" \
  "app/botantler-1" \
  "chore/copilot-plugin-v7.192.11" \
  "chore(copilot-plugin): release v7.192.11" \
  "${ksail_head}" \
  "${ksail_files}" \
  "${ksail_commits}"

expect_review_required \
  "agent-plugins skill-only update" \
  "agent-plugins" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${agent_plugins_skills_head}" \
  "${agent_plugins_skills_files}" \
  "${agent_plugins_skills_commits}"

expect_review_required \
  "agent-plugins update with generated version files" \
  "agent-plugins" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" \
  "${agent_plugins_versioned_files}" \
  "${agent_plugins_versioned_commits}"
# monorepo#4928: with no per-skill path, a Codex manifest qualifies only for a plugin whose skill changed.
expect_review_required "agent-plugins update with the changed plugin's Codex manifest" \
  agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" \
  "$(jq -c '. + ["plugins/github/.codex-plugin/plugin.json"]' <<<"${agent_plugins_versioned_files}")" \
  "${agent_plugins_versioned_commits}"
expect_review_gated "agent-plugins update with an unchanged plugin's Codex manifest" \
  agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" \
  "$(jq -c '. + ["plugins/ksail/.codex-plugin/plugin.json"]' <<<"${agent_plugins_versioned_files}")" \
  "${agent_plugins_versioned_commits}"

# agent-plugins opens one updater PR per skill (agent-plugins#241). This fixture is the shape of
# agent-plugins#245 before any adaptation: the App-signed sync commit, then the caller's digest
# refresh and version bump. It is a genuine updater PR, so it takes the review path (3), never 0.
# Its file set is the one left after agent-plugins#709 deleted the second manifest set.
per_skill_path="plugins/agentic-engineering/skills/agent-improvement"
per_skill_branch="deps/agent-skills-update-agentic-engineering-skills-agent-improvement"
per_skill_title="chore(deps): update agent skills (${per_skill_path})"
per_skill_head="7bd0bb68d7090b002e0b01e6e79868e32158f2ca"
per_skill_files="$(jq -cn --arg p "${per_skill_path}" '[
  ".claude-plugin/marketplace.json",
  "plugins/agentic-engineering/.claude-plugin/plugin.json",
  "plugins/agentic-engineering/resources/provider-neutral.desired-state.json",
  "\($p)/SKILL.md", "\($p)/references/prioritization-flow.md"
]')"
per_skill_sync="$(jq -cn --arg m "${per_skill_title}" '{
  sha: "98c87eba2e84c1b96da4fd22e922c7bace4ecd7c",
  author_login: "botantler-1[bot]",
  author_name: "botantler-1[bot]",
  author_email: "185060876+botantler-1[bot]@users.noreply.github.com",
  committer_login: "web-flow",
  committer_name: "GitHub",
  committer_email: "noreply@github.com",
  message: $m,
  verified: true
}')"
per_skill_follow_up() {
  jq -cn --arg sha "$1" --arg m "$2" '{
    sha: $sha,
    author_login: "github-actions[bot]",
    author_name: "github-actions[bot]",
    author_email: "41898282+github-actions[bot]@users.noreply.github.com",
    committer_login: "github-actions[bot]",
    committer_name: "github-actions[bot]",
    committer_email: "41898282+github-actions[bot]@users.noreply.github.com",
    message: $m
  }'
}
per_skill_digest="$(per_skill_follow_up d43631355a99f180f419715b10c00b496dd7e379 \
  "chore(deps): refresh desired-state digests for synced content")"
per_skill_bump="$(per_skill_follow_up "${per_skill_head}" "chore(deps): bump versions of changed plugins")"
# The classifier requires the list to end at the head the PR names, whatever the commit order.
per_skill_commits() {
  jq -s -c --arg head "${per_skill_head}" '.[-1].sha = $head' | with_commit_dates
}
per_skill_commits_json="$(printf '%s\n' "${per_skill_sync}" "${per_skill_digest}" "${per_skill_bump}" | per_skill_commits)"
per_skill_args=(agent-plugins app/botantler-1 "${per_skill_branch}" "${per_skill_title}" "${per_skill_head}")

# monorepo#4531: the same App now combines generated metadata into one signed follow-up.
# It must remain review-required (3), including when no desired-state digest changed.
signed_metadata=$(jq -c --arg sha "$per_skill_head" '
  .sha=$sha | .message="chore(deps): refresh plugin metadata for synced content"' <<<"$per_skill_sync")
signed_metadata_commits=$(printf '%s\n' "$per_skill_sync" "$signed_metadata" | per_skill_commits)
signed_metadata_files=$(jq -c '. + ["plugins/agentic-engineering/CHANGELOG.md"]' <<<"$per_skill_files")
expect_review_required "App-signed combined skill metadata requires semantic review" \
  "${per_skill_args[@]}" "$signed_metadata_files" "$signed_metadata_commits"
expect_review_required "App-signed combined metadata without a moved digest" \
  "${per_skill_args[@]}" \
  "$(jq -c 'map(select(endswith(".desired-state.json")|not))' <<<"$signed_metadata_files")" \
  "$signed_metadata_commits"
for field in author_login author_name author_email committer_login committer_name committer_email; do
  expect_review_gated "combined metadata with incorrect $field" \
    "${per_skill_args[@]}" "$signed_metadata_files" \
    "$(jq -c --arg field "$field" '.[-1][$field]="other"' <<<"$signed_metadata_commits")"
done
expect_review_gated "unsigned combined metadata" "${per_skill_args[@]}" "$signed_metadata_files" \
  "$(jq -c '.[-1].verified=false' <<<"$signed_metadata_commits")"
expect_review_gated "combined metadata without native signature evidence" "${per_skill_args[@]}" "$signed_metadata_files" \
  "$(jq -c 'del(.[-1].verified)' <<<"$signed_metadata_commits")"
expect_review_gated "combined metadata following a legacy unsigned sync" "${per_skill_args[@]}" "$signed_metadata_files" \
  "$(jq -c --argjson legacy "$(jq -c '.[0]' <<<"$agent_plugins_skills_commits")" \
    '.[0] |= (. + ($legacy | del(.sha,.message)))' <<<"$signed_metadata_commits" | jq -c 'del(.[0].verified)')"
expect_review_gated "duplicate combined metadata" "${per_skill_args[@]}" "$signed_metadata_files" \
  "$(jq -c '. + [.[-1]]' <<<"$signed_metadata_commits")"
expect_review_gated "combined metadata mixed with a legacy digest" "${per_skill_args[@]}" "$signed_metadata_files" \
  "$(jq -c --argjson digest "$per_skill_digest" '.[:1]+[$digest]+.[1:]' <<<"$signed_metadata_commits" | with_commit_dates)"
expect_review_gated "combined metadata missing release notes" "${per_skill_args[@]}" "$per_skill_files" "$signed_metadata_commits"
expect_review_gated "combined metadata with unrelated code" "${per_skill_args[@]}" \
  "$(jq -c '. + ["scripts/unrelated.sh"]' <<<"$signed_metadata_files")" "$signed_metadata_commits"
# monorepo#4928: the bump also writes the plugin's Codex manifest (agent-plugins#685's file set).
expect_review_required "combined metadata with the plugin's Codex manifest" "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/agentic-engineering/.codex-plugin/plugin.json"]' <<<"$signed_metadata_files")" \
  "$signed_metadata_commits"
expect_review_gated "combined metadata with another plugin's Codex manifest" "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/ksail/.codex-plugin/plugin.json"]' <<<"$signed_metadata_files")" \
  "$signed_metadata_commits"
expect_review_gated "combined metadata with a Codex file that is not the manifest" "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/agentic-engineering/.codex-plugin/mcp.json"]' <<<"$signed_metadata_files")" \
  "$signed_metadata_commits"

expect_review_required "agent-plugins per-skill update" \
  "${per_skill_args[@]}" "${per_skill_files}" "${per_skill_commits_json}"
# Since agent-plugins#247 the bump commit also writes the plugin's release notes.
expect_review_required "agent-plugins per-skill update, bump carrying release notes" \
  "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/agentic-engineering/CHANGELOG.md"]' <<<"${per_skill_files}")" \
  "$(printf '%s\n' "${per_skill_sync}" "${per_skill_digest}" "$(per_skill_follow_up "${per_skill_head}" \
    "chore(deps): bump plugin versions and record skill updates")" | per_skill_commits)"
# The updater job always refreshes digests before it bumps, so the reverse order is not its output.
expect_review_gated "agent-plugins per-skill update, bump before digest refresh" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "${per_skill_sync}" "${per_skill_bump}" "${per_skill_digest}" | per_skill_commits)"
expect_review_required "agent-plugins per-skill update, sync commit only" \
  "${per_skill_args[@]}" "[\"${per_skill_path}/SKILL.md\"]" \
  "$(printf '%s\n' "${per_skill_sync}" | per_skill_commits)"
expect_review_required "agent-plugins per-skill update, legacy unsigned sync commit" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "$(jq -c '.author_login = "devantler" | .author_name = "devantler"
    | .author_email = "26203420+devantler@users.noreply.github.com"
    | .committer_login = "github-actions[bot]" | .committer_name = "github-actions[bot]"
    | .committer_email = "41898282+github-actions[bot]@users.noreply.github.com"
    | del(.verified)' <<<"${per_skill_sync}")" "${per_skill_digest}" "${per_skill_bump}" | per_skill_commits)"
expect_review_required "agent-plugins single-PR update with a digest refresh" \
  agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" \
  "$(jq -c '. + ["plugins/github/resources/provider-neutral.desired-state.json"]' <<<"${agent_plugins_versioned_files}")" \
  "$(jq -c --argjson d "${per_skill_digest}" '.[:1] + [$d] + .[1:]' <<<"${agent_plugins_versioned_commits}" | with_commit_dates)"
# The refresh job is the only writer of a desired-state file and commits only when it changed one,
# so the file and the refresh commit arrive together or not at all.
expect_review_gated "agent-plugins per-skill update changing desired state without the digest refresh" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "${per_skill_sync}" "${per_skill_bump}" | per_skill_commits)"
expect_review_gated "agent-plugins single-PR update with a digest refresh but no desired-state change" \
  agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" "${agent_plugins_versioned_files}" \
  "$(jq -c --argjson d "${per_skill_digest}" '.[:1] + [$d] + .[1:]' <<<"${agent_plugins_versioned_commits}" | with_commit_dates)"

# Negative controls: each one breaks a single conjunct of the fixture above.
expect_review_gated "agent-plugins per-skill update carrying both bump wordings" \
  "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/agentic-engineering/CHANGELOG.md"]' <<<"${per_skill_files}")" \
  "$(printf '%s\n' "${per_skill_sync}" \
    "$(per_skill_follow_up 1111111111111111111111111111111111111111 \
      "chore(deps): bump versions of changed plugins")" \
    "$(per_skill_follow_up "${per_skill_head}" \
      "chore(deps): bump plugin versions and record skill updates")" | per_skill_commits)"
expect_review_gated "agent-plugins per-skill update with a changelog but no release-notes bump" \
  "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/agentic-engineering/CHANGELOG.md"]' <<<"${per_skill_files}")" \
  "$(printf '%s\n' "${per_skill_sync}" "${per_skill_digest}" | per_skill_commits)"
# A skill may ship its own CHANGELOG.md as ordinary skill content; only the plugin-root one is
# release notes, so the skill's own file must not count against the plugin set.
expect_review_required "agent-plugins per-skill update whose skill ships its own changelog" \
  "${per_skill_args[@]}" \
  "$(jq -c --arg p "${per_skill_path}" \
    '. + ["plugins/agentic-engineering/CHANGELOG.md", ($p + "/CHANGELOG.md")]' <<<"${per_skill_files}")" \
  "$(printf '%s\n' "${per_skill_sync}" "${per_skill_digest}" "$(per_skill_follow_up "${per_skill_head}" \
    "chore(deps): bump plugin versions and record skill updates")" | per_skill_commits)"
expect_review_gated "agent-plugins per-skill update with the release-notes bump but no changelog" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "${per_skill_sync}" "${per_skill_digest}" "$(per_skill_follow_up "${per_skill_head}" \
    "chore(deps): bump plugin versions and record skill updates")" | per_skill_commits)"
expect_review_gated "agent-plugins per-skill update with a changelog and the legacy bump" \
  "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/agentic-engineering/CHANGELOG.md"]' <<<"${per_skill_files}")" \
  "${per_skill_commits_json}"
agent_plugins_release_notes_commits="$(jq -c \
  '.[-1].message = "chore(deps): bump plugin versions and record skill updates"' \
  <<<"${agent_plugins_versioned_commits}")"
expect_review_required "agent-plugins single-PR update with its own plugin's release notes" \
  agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" \
  "$(jq -c '. + ["plugins/github/CHANGELOG.md"]' <<<"${agent_plugins_versioned_files}")" \
  "${agent_plugins_release_notes_commits}"
# The release-notes bump writes a changelog for EVERY plugin whose skills changed, so a two-plugin
# batch carrying only one of them is not updater output (a positive control carries both).
agent_plugins_two_plugin_files="$(jq -c '. + ["plugins/engineering-practices/.claude-plugin/plugin.json",
  "plugins/engineering-practices/skills/refactor/SKILL.md"]' \
  <<<"${agent_plugins_versioned_files}")"
expect_review_required "agent-plugins single-PR two-plugin update with both plugins' release notes" \
  agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" \
  "$(jq -c '. + ["plugins/github/CHANGELOG.md", "plugins/engineering-practices/CHANGELOG.md"]' \
    <<<"${agent_plugins_two_plugin_files}")" \
  "${agent_plugins_release_notes_commits}"
expect_review_gated "agent-plugins single-PR two-plugin update with one plugin's release notes missing" \
  agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" \
  "$(jq -c '. + ["plugins/github/CHANGELOG.md"]' <<<"${agent_plugins_two_plugin_files}")" \
  "${agent_plugins_release_notes_commits}"
expect_review_gated "agent-plugins single-PR update with another plugin's release notes" \
  agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
  "${agent_plugins_versioned_head}" \
  "$(jq -c '. + ["plugins/agentic-engineering/CHANGELOG.md"]' <<<"${agent_plugins_versioned_files}")" \
  "${agent_plugins_release_notes_commits}"
expect_review_gated "agent-plugins per-skill update carrying another plugin's release notes" \
  "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/engineering-practices/CHANGELOG.md"]' <<<"${per_skill_files}")" \
  "${per_skill_commits_json}"
# End to end, matches_changelog_bump rejects a foreign changelog before the file boundary is the
# deciding check, so a regression in the per-skill file predicate would go unseen there. Exercise
# that predicate on its own.
files_predicate_src="$(sed -n '/^matches_agent_plugins_review_files()/,/^}/p' "${classifier}")"
[[ -n "${files_predicate_src}" ]] || fail "could not extract matches_agent_plugins_review_files"
files_predicate() {
  (
    eval "${files_predicate_src}"
    # shellcheck disable=SC2034  # read by the eval'd predicate
    files_json="$2"
    matches_agent_plugins_review_files "$1"
  )
}
files_predicate "${per_skill_path}" \
  "$(jq -c '. + ["plugins/agentic-engineering/CHANGELOG.md"]' <<<"${per_skill_files}")" ||
  fail "per-skill file boundary rejects its own plugin's changelog"
if files_predicate "${per_skill_path}" \
  "$(jq -c '. + ["plugins/engineering-practices/CHANGELOG.md"]' <<<"${per_skill_files}")"; then
  fail "per-skill file boundary admits another plugin's changelog"
fi
# agent-plugins#709 deleted the second manifest set, so the updater no longer writes
# `.github/plugin/marketplace.json` or a top-level `plugins/<p>/plugin.json`. Each control adds one
# such file to a fixture the predicate accepts and that reads 3 end to end, so the file boundary
# alone rejects it; end to end the updater still names itself on stderr, as an unexpected updater.
files_predicate "${per_skill_path}" "${per_skill_files}" ||
  fail "per-skill file boundary rejects the post-#709 per-skill file set"
files_predicate "" "${agent_plugins_versioned_files}" ||
  fail "single-PR file boundary rejects the post-#709 file set"
expect_updater_untrusted() { # expect_updater_untrusted <name> <stderr note> <classifier args...>
  local name="$1" want="$2" err
  shift 2
  expect_review_gated "${name}" "$@"
  err="$("${classifier}" "$@" 2>&1 >/dev/null)" || true
  [[ "${err}" == "programmed-bot-review-exemption: ${want}" ]] ||
    fail "${name}: stderr '${err}', want '${want}'"
}
for legacy_manifest in ".github/plugin/marketplace.json" "plugins/agentic-engineering/plugin.json"; do
  legacy_files="$(jq -c --arg f "${legacy_manifest}" '. + [$f]' <<<"${per_skill_files}")"
  if files_predicate "${per_skill_path}" "${legacy_files}"; then
    fail "per-skill file boundary admits the deleted ${legacy_manifest} (agent-plugins#709)"
  fi
  expect_updater_untrusted "agent-plugins per-skill update writing the deleted ${legacy_manifest}" \
    "agent-plugins per-skill updater PR with unexpected files or commit provenance; treated as untrusted" \
    "${per_skill_args[@]}" "${legacy_files}" "${per_skill_commits_json}"
done
for legacy_manifest in ".github/plugin/marketplace.json" "plugins/github/plugin.json"; do
  legacy_files="$(jq -c --arg f "${legacy_manifest}" '. + [$f]' <<<"${agent_plugins_versioned_files}")"
  if files_predicate "" "${legacy_files}"; then
    fail "single-PR file boundary admits the deleted ${legacy_manifest} (agent-plugins#709)"
  fi
  expect_updater_untrusted "agent-plugins single-PR update writing the deleted ${legacy_manifest}" \
    "agent-plugins updater PR with unexpected files or commit provenance; treated as untrusted" \
    agent-plugins app/botantler-1 deps/agent-skills-update "chore(deps): update agent skills" \
    "${agent_plugins_versioned_head}" "${legacy_files}" "${agent_plugins_versioned_commits}"
done
expect_review_gated "agent-plugins per-skill branch naming another skill" \
  agent-plugins app/botantler-1 "deps/agent-skills-update-agentic-engineering-skills-agent-instructions" \
  "${per_skill_title}" "${per_skill_head}" "${per_skill_files}" "${per_skill_commits_json}"
# Branch, title and files all name agent-instructions, so only the sync commit's message disagrees.
expect_review_gated "agent-plugins per-skill title naming another skill than its commit" \
  agent-plugins app/botantler-1 "deps/agent-skills-update-agentic-engineering-skills-agent-instructions" \
  "chore(deps): update agent skills (plugins/agentic-engineering/skills/agent-instructions)" \
  "${per_skill_head}" "${per_skill_files//agent-improvement/agent-instructions}" "${per_skill_commits_json}"
expect_review_gated "agent-plugins per-skill update touching a second skill" \
  "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/agentic-engineering/skills/agent-instructions/SKILL.md"]' <<<"${per_skill_files}")" \
  "${per_skill_commits_json}"
expect_review_gated "agent-plugins per-skill update touching another plugin's manifest" \
  "${per_skill_args[@]}" \
  "$(jq -c '. + ["plugins/github/.claude-plugin/plugin.json"]' <<<"${per_skill_files}")" "${per_skill_commits_json}"
expect_review_gated "agent-plugins per-skill sync commit without the suffixed message" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "$(jq -c '.message = "chore(deps): update agent skills"' <<<"${per_skill_sync}")" \
    "${per_skill_digest}" "${per_skill_bump}" | per_skill_commits)"
expect_review_gated "agent-plugins per-skill App-shaped sync commit GitHub did not sign" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "$(jq -c '.verified = false' <<<"${per_skill_sync}")" \
    "${per_skill_digest}" "${per_skill_bump}" | per_skill_commits)"
expect_review_gated "agent-plugins per-skill update with an adaptation commit" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "${per_skill_sync}" "${per_skill_digest}" "${per_skill_bump}" \
    "$(per_skill_follow_up 1111111111111111111111111111111111111111 "docs: record the release")" | per_skill_commits)"
expect_review_gated "agent-plugins per-skill update with a repeated follow-up commit" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "${per_skill_sync}" "${per_skill_bump}" "${per_skill_bump}" | per_skill_commits)"
# The token broker (ADR 0020) mints each token from either org App, so the second App may open the
# PR and sign its commits; the two follow-up jobs mint their own tokens, so they may also differ.
expect_review_required "agent-plugins per-skill update opened by the second App" \
  agent-plugins app/botantler-2 "${per_skill_branch}" "${per_skill_title}" "${per_skill_head}" \
  "${per_skill_files}" "${per_skill_commits_json}"
botantler_2_identity='.author_login = "botantler-2[bot]" | .author_name = "botantler-2[bot]"
  | .author_email = "296234498+botantler-2[bot]@users.noreply.github.com"'
expect_review_required "agent-plugins per-skill update whose sync commit the second App signed" \
  "${per_skill_args[@]}" "${per_skill_files}" \
  "$(printf '%s\n' "$(jq -c "${botantler_2_identity}" <<<"${per_skill_sync}")" \
    "${per_skill_digest}" "${per_skill_bump}" | per_skill_commits)"
expect_review_required "App-signed combined metadata whose follow-up the other App signed" \
  "${per_skill_args[@]}" "$signed_metadata_files" \
  "$(jq -c ".[1] |= (${botantler_2_identity})" <<<"$signed_metadata_commits")"
# Exactly those two Apps: an App outside the pair, a look-alike login, the REST spelling or the
# other App's numeric ID is not the updater.
for other_author in app/botantler-3 app/botantler app/Botantler-2 "botantler-2[bot]" botantler-2 devantler; do
  expect_review_gated "agent-plugins per-skill update from ${other_author}" \
    agent-plugins "${other_author}" "${per_skill_branch}" "${per_skill_title}" "${per_skill_head}" \
    "${per_skill_files}" "${per_skill_commits_json}"
done
for other_identity in \
  '.author_login = "botantler-3[bot]" | .author_name = "botantler-3[bot]" | .author_email = "296234499+botantler-3[bot]@users.noreply.github.com"' \
  '.author_login = "botantler-2[bot]" | .author_name = "botantler-2[bot]" | .author_email = "185060876+botantler-2[bot]@users.noreply.github.com"' \
  '.author_login = "botantler-2" | .author_name = "botantler-2" | .author_email = "296234498+botantler-2@users.noreply.github.com"' \
  '.author_name = "botantler-2[bot]"'; do
  expect_review_gated "agent-plugins per-skill sync commit signed as ${other_identity}" \
    "${per_skill_args[@]}" "${per_skill_files}" \
    "$(printf '%s\n' "$(jq -c "${other_identity}" <<<"${per_skill_sync}")" \
      "${per_skill_digest}" "${per_skill_bump}" | per_skill_commits)"
done

# An installed skill root holds copies from many upstreams, and the copied frontmatter naming the
# upstream is written by that upstream. So authorization comes from the reviewed allowlist beside the
# classifier, and the frontmatter is only a corroborator that can withdraw the carve-out, never grant
# it (#2614). `ways-of-working` is the one genuinely suite-owned skill installed in each consumer.
suite_skill_owner="https://github.com/devantler-tech/agent-plugins"
allowed_skills_files='[".agents/skills/ways-of-working/SKILL.md"]'
allowed_skills_owners="$(jq -cn --arg o "${suite_skill_owner}" '{
  ".agents/skills/ways-of-working": $o
}')"
# The attack this exists to stop: a third-party release edits its own frontmatter to claim the suite
# upstream, the updater copies that claim verbatim, and a payload-derived check would read it back as
# proof of ownership.
forged_owner_claim="$(jq -cn --arg o "${suite_skill_owner}" '{
  ".agents/skills/gh-stack": $o
}')"
# A skill that IS allowlisted but whose copied frontmatter no longer names the reviewed upstream —
# an upstream handover shows up here before anyone notices it anywhere else.
drifted_owner_claim='{".agents/skills/ways-of-working":"https://github.com/github/awesome-copilot"}'
lookalike_owner_claim="$(jq -cn --arg o "${suite_skill_owner}-v2" '{
  ".agents/skills/ways-of-working": $o
}')"
mixed_batch_files='[".agents/skills/ways-of-working/SKILL.md",".agents/skills/gh-stack/SKILL.md"]'
# `gh-stack` declaring its real third-party upstream — the honest, unforged case.
ksail_skills_owners='{".agents/skills/gh-stack":"https://github.com/github/gh-stack"}'

expect_exempt \
  "Platform update touching only an allowlisted suite-owned skill" \
  "platform" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${platform_skills_head}" \
  "${allowed_skills_files}" \
  "${platform_skills_commits}" \
  "${allowed_skills_owners}"

# The updater signs its commit through the GitHub API, so an unadapted head is authored by the
# updater App itself and committed by `web-flow` (#3126). That shape is recognised only with the exact
# App login, name and numeric-ID email for the repository.
signed_skills_commit() {
  jq -cn --arg head "$1" --arg login "$2" --arg id "$3" --arg committer "${4:-web-flow}" \
    --arg verified "${5:-true}" '[{
    sha: $head,
    author_login: $login,
    author_name: $login,
    author_email: "\($id)+\($login)@users.noreply.github.com",
    committer_login: $committer,
    committer_name: "GitHub",
    committer_email: "noreply@github.com",
    message: "chore(deps): update agent skills"
  } + (if $verified == "absent" then {} else {verified: ($verified == "true")} end)]' | with_commit_dates
}
platform_signed_commits="$(signed_skills_commit "${platform_skills_head}" "botantler-1[bot]" "185060876")"
ksail_signed_commits="$(signed_skills_commit "${ksail_skills_head}" "botantler-1[bot]" "185060876")"

expect_exempt \
  "Platform App-signed update touching only an allowlisted suite-owned skill" \
  "platform" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" "${platform_signed_commits}" \
  "${allowed_skills_owners}"

# Agents and programmed updaters author as the same two Apps (ADR 0020, monorepo#5182). This takes the
# exempt fixture above and changes only its branch, so nothing but the agent namespace can cost it the
# exemption. The rules must also say that such a PR is agent work, and never merged with --auto.
for agent_namespace in $(jq -r '.instances[].namespace' "${repo_root}/.claude/plugin-consumption/agent-instances.json"); do
  for agent_branch in "${agent_namespace}/6606-broker" "${agent_namespace}/deps/agent-skills-update"; do
    for agent_app in app/botantler-1 app/botantler-2; do
      expect_review_gated "agent branch ${agent_branch} authored by ${agent_app}" \
        "platform" "${agent_app}" "${agent_branch}" "chore(deps): update agent skills" \
        "${platform_skills_head}" "${allowed_skills_files}" "${platform_signed_commits}" \
        "${allowed_skills_owners}"
    done
  done
  for agent_rule_file in .claude/guides/merge-policy.md .claude/guides/trust-and-input.md .claude/skills/portfolio-maintenance/SKILL.md; do
    # shellcheck disable=SC2016 # literal Markdown code span.
    grep -Fq '`'"${agent_namespace}"'/*`' "${repo_root}/${agent_rule_file}" ||
      fail "${agent_rule_file} does not name the agent namespace ${agent_namespace}/*"
  done
done
[[ "$(jq '.instances | length' "${repo_root}/.claude/plugin-consumption/agent-instances.json")" -ge 3 ]] ||
  fail "the instance registry lists no agent namespaces, so the agent-branch checks examined nothing"
# shellcheck disable=SC2016 # literal Markdown code spans.
require_trust_rule AGENTS.md 'Trust gate — who may be auto-driven' \
  '`--auto` only for `github-actions`, `botantler-1` and `botantler-2`, never from an agent namespace; every other PR uses'
# shellcheck disable=SC2016 # literal Markdown code spans.
require_trust_rule AGENTS.md 'Trust gate — who may be auto-driven' \
  'Never `--admin`. Never dequeue to merge directly.'
require_trust_rule .claude/guides/merge-policy.md 'Merge policy — drive every actionable PR' \
  'Never take a queued PR out of the queue to merge it directly'
# shellcheck disable=SC2016
require_trust_rule .claude/guides/trust-and-input.md 'Trust gate — who may be auto-driven' \
  'is agent work: it is never review-exempt and never merged with `--auto`'
# shellcheck disable=SC2016
require_trust_rule .claude/guides/merge-policy.md 'Merge policy — drive every actionable PR' \
  'A botantler PR from an agent namespace is agent work, never automation.'

# The stdin shape's own contract, anchored on the live allowlisted updater above (#4523) so each negative case
# differs from a known exit 0 by exactly one change: keys are exact, the only argv is `--input -`,
# and a null or omitted skill_owners map keeps the updater review-required.
updater_stdin_payload="$(jq -nc \
  --arg head "${platform_skills_head}" --argjson files "${allowed_skills_files}" --argjson commits "${platform_signed_commits}" \
  --argjson owners "${allowed_skills_owners}" \
  '{repo: "platform", author: "app/botantler-1", head_ref: "deps/agent-skills-update",
    title: "chore(deps): update agent skills", head_oid: $head, files: $files,
    commits: $commits, skill_owners: $owners}')"
expect_stdin_rc() {
  local name="$1" want="$2" payload="$3"
  shift 3
  local rc
  if "${classifier}" "$@" <<<"${payload}"; then rc=0; else rc=$?; fi
  [[ "${rc}" -eq "${want}" ]] || fail "classifier stdin ${name}: exit ${rc}, want ${want}"
}
expect_stdin_rc "baseline" 0 "${updater_stdin_payload}" --input -
expect_stdin_rc "null skill_owners" 3 \
  "$(jq -c '.skill_owners = null' <<<"${updater_stdin_payload}")" --input -
expect_stdin_rc "omitted skill_owners" 3 \
  "$(jq -c 'del(.skill_owners)' <<<"${updater_stdin_payload}")" --input -
expect_stdin_rc "unknown key" 2 \
  "$(jq -c '.extra = "x"' <<<"${updater_stdin_payload}")" --input -
expect_stdin_rc "missing key" 2 "$(jq -c 'del(.title)' <<<"${updater_stdin_payload}")" --input -
expect_stdin_rc "non-string scalar" 2 "$(jq -c '.repo = 1' <<<"${updater_stdin_payload}")" --input -
expect_stdin_rc "non-object input" 2 '[]' --input -
expect_stdin_rc "path instead of stdin" 2 "${updater_stdin_payload}" --input /dev/stdin
expect_stdin_rc "trailing argument" 2 "${updater_stdin_payload}" --input - extra

# Exit 2 names its failed check in one stderr line, so a caller can tell a payload it built wrongly
# from an environment it cannot fix (monorepo#3101). The verdicts above stay silent on stderr.
expect_error_reason() {
  local name="$1" want="$2" payload="$3" rc err
  shift 3
  if err="$("${classifier}" "$@" 2>&1 >/dev/null <<<"${payload}")"; then rc=0; else rc=$?; fi
  [[ "${rc}" -eq 2 ]] || fail "classifier ${name}: exit ${rc}, want 2"
  [[ "${err}" == "programmed-bot-review-exemption: ${want}" ]] ||
    fail "classifier ${name}: stderr '${err}', want '${want}'"
}
updater_args=("platform" "app/botantler-1" "deps/agent-skills-update"
  "chore(deps): update agent skills" "${platform_skills_head}" "${allowed_skills_files}")
if err="$("${classifier}" --input - 2>&1 >/dev/null <<<"${updater_stdin_payload}")"; then
  [[ -z "${err}" ]] || fail "classifier writes stderr on an exempt verdict: ${err}"
else
  fail "classifier stdin baseline no longer exempt"
fi
expect_error_reason "stdin missing key" "stdin is missing key title" \
  "$(jq -c 'del(.title)' <<<"${updater_stdin_payload}")" --input -
expect_error_reason "stdin unknown key" "stdin has unexpected key extra" \
  "$(jq -c '.extra = "x"' <<<"${updater_stdin_payload}")" --input -
expect_error_reason "stdin non-string" "stdin repo is number, not a string" \
  "$(jq -c '.repo = 1' <<<"${updater_stdin_payload}")" --input -
expect_error_reason "stdin files" "stdin files is string, not an array" \
  "$(jq -c '.files = "x"' <<<"${updater_stdin_payload}")" --input -
expect_error_reason "stdin skill_owners" "stdin skill_owners is array, not an object or null" \
  "$(jq -c '.skill_owners = []' <<<"${updater_stdin_payload}")" --input -
expect_error_reason "stdin non-object" "stdin is not one JSON object" '[]' --input -
expect_error_reason "stdin not JSON" "stdin is not one JSON object" 'not json' --input -
expect_error_reason "arity" "expected 7 or 8 arguments or --input -, got 2" \
  "${updater_stdin_payload}" --input /dev/stdin
expect_error_reason "head-oid" "head-oid is not a full 40-character lowercase hex SHA" "" \
  "${updater_args[@]:0:4}" "${platform_skills_head:0:10}" "${allowed_skills_files}" "${platform_signed_commits}"
expect_error_reason "files" "files-json is not a JSON array of strings" "" \
  "${updater_args[@]:0:5}" '[1]' "${platform_signed_commits}"
expect_error_reason "commits not JSON" "commits-json is not valid JSON" "" "${updater_args[@]}" '['
expect_error_reason "commits object" "commits-json is object, not an array" "" "${updater_args[@]}" '{}'
expect_error_reason "commits empty" "commits-json is empty" "" "${updater_args[@]}" '[]'
expect_error_reason "commit not object" "commit[0] is string, not an object" "" "${updater_args[@]}" '["x"]'
expect_error_reason "partial commit" "commit[0] is missing key author_date" "" "${updater_args[@]}" \
  "$(jq -c --arg head "${platform_skills_head}" '[{sha: $head, message: "m"}]' <<<'null')"
expect_error_reason "extra commit key" "commit[0] has unexpected key login" "" "${updater_args[@]}" \
  "$(jq -c '.[0].login = "x"' <<<"${platform_signed_commits}")"
expect_error_reason "null login" "commit[0].author_login is null, not a string" "" "${updater_args[@]}" \
  "$(jq -c '.[0].author_login = null' <<<"${platform_signed_commits}")"
expect_error_reason "short sha" "commit[0].sha is not a 40-character lowercase hex SHA" "" \
  "${updater_args[@]}" "$(jq -c '.[0].sha = "abc"' <<<"${platform_signed_commits}")"
expect_error_reason "bad date" "commit[0].committer_date is not YYYY-MM-DDTHH:MM:SSZ" "" \
  "${updater_args[@]}" "$(jq -c '.[0].committer_date = "2026-07-18"' <<<"${platform_signed_commits}")"
expect_error_reason "second commit" "commit[1] is missing key sha" "" "${updater_args[@]}" \
  "$(jq -c '. + [.[0] | del(.sha)]' <<<"${platform_signed_commits}")"
expect_error_reason "stale head" "the last commit in commits-json is not head-oid (stale or partial commit list)" "" \
  "${updater_args[@]:0:4}" "${tap_bump_head}" "${allowed_skills_files}" "${platform_signed_commits}"
expect_error_reason "skill owners" "skill-owners-json is not a JSON object of string or null values" "" \
  "${updater_args[@]}" "${platform_signed_commits}" '[]'
expect_error_reason "foreign owner" "repo must be a bare name or devantler-tech/<name>" "" \
  "other-org/platform" "${updater_args[@]:1}" "${platform_signed_commits}"
expect_error_reason "empty repo" "repo must be a bare name or devantler-tech/<name>" "" \
  "" "${updater_args[@]:1}" "${platform_signed_commits}"
no_jq_path="$(mktemp -d)"
if err="$(PATH="${no_jq_path}" "${BASH}" "${classifier}" --input - 2>&1 >/dev/null <<<'{}')"; then
  fail "classifier ran without jq"
else
  rc=$?
  [[ "${rc}" -eq 2 && "${err}" == "programmed-bot-review-exemption: jq is not installed" ]] ||
    fail "classifier without jq: exit ${rc}, stderr '${err}'"
fi
rmdir "${no_jq_path}"

# `devantler-tech/<name>` is the form the survey digest and `gh --repo` print. It names the same
# repository, so it must reach the same verdict, never a "not exempt" the arms never examined
# (monorepo#3140).
expect_exempt "owner-qualified repo" "devantler-tech/platform" "${updater_args[@]:1}" "${platform_signed_commits}" "${allowed_skills_owners}"

expect_review_required \
  "KSail App-signed update touching a third-party skill" \
  "ksail" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${ksail_skills_head}" "${ksail_skills_files}" "${ksail_signed_commits}" \
  "${ksail_skills_owners}"

# Either org App may open the PR and sign its commit (ADR 0020), in any pairing.
for platform_author in app/botantler-1 app/botantler-2; do
  expect_exempt \
    "Platform update opened by ${platform_author} and signed by the second App" \
    "platform" "${platform_author}" "deps/agent-skills-update" "chore(deps): update agent skills" \
    "${platform_skills_head}" "${allowed_skills_files}" \
    "$(signed_skills_commit "${platform_skills_head}" "botantler-2[bot]" "296234498")" \
    "${allowed_skills_owners}"
done
expect_exempt \
  "Platform update opened by the second App and signed by the first" \
  "platform" "app/botantler-2" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" "${platform_signed_commits}" \
  "${allowed_skills_owners}"
expect_review_required \
  "KSail update opened and signed by the second App touching a third-party skill" \
  "ksail" "app/botantler-2" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${ksail_skills_head}" "${ksail_skills_files}" \
  "$(signed_skills_commit "${ksail_skills_head}" "botantler-2[bot]" "296234498")" \
  "${ksail_skills_owners}"

expect_review_gated \
  "Platform update signed as an App outside the pair" \
  "platform" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" \
  "$(signed_skills_commit "${platform_skills_head}" "botantler-3[bot]" "296234499")" \
  "${allowed_skills_owners}"
expect_review_gated \
  "Platform update signed as the second App with the first App's numeric ID" \
  "platform" "app/botantler-2" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" \
  "$(signed_skills_commit "${platform_skills_head}" "botantler-2[bot]" "185060876")" \
  "${allowed_skills_owners}"
expect_review_gated \
  "Platform update signed as the bare second App login" \
  "platform" "app/botantler-2" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" \
  "$(signed_skills_commit "${platform_skills_head}" "botantler-2" "296234498")" \
  "${allowed_skills_owners}"
for platform_author in app/botantler-3 app/botantler "botantler-2[bot]" botantler-2; do
  expect_review_gated \
    "Platform update opened by ${platform_author}" \
    "platform" "${platform_author}" "deps/agent-skills-update" "chore(deps): update agent skills" \
    "${platform_skills_head}" "${allowed_skills_files}" "${platform_signed_commits}" \
    "${allowed_skills_owners}"
done

expect_review_gated \
  "Platform App-authored update with a numeric ID that is not the App's" \
  "platform" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" \
  "$(signed_skills_commit "${platform_skills_head}" "botantler-1[bot]" "1")" \
  "${allowed_skills_owners}"

# The identities are claims anyone who can push can write; only GitHub's signature verdict proves
# GitHub made the commit. An unverified or unreported verdict must not reach the signed arm.
expect_review_gated \
  "Platform App-shaped update whose signature GitHub did not verify" \
  "platform" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" \
  "$(signed_skills_commit "${platform_skills_head}" "botantler-1[bot]" "185060876" "web-flow" "false")" \
  "${allowed_skills_owners}"

expect_review_gated \
  "Platform App-shaped update whose caller did not report the signature verdict" \
  "platform" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" \
  "$(signed_skills_commit "${platform_skills_head}" "botantler-1[bot]" "185060876" "web-flow" "absent")" \
  "${allowed_skills_owners}"

expect_review_gated \
  "Platform App-authored update not committed by web-flow" \
  "platform" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" \
  "$(signed_skills_commit "${platform_skills_head}" "botantler-1[bot]" "185060876" "devantler")" \
  "${allowed_skills_owners}"

# "The updater with unexpected provenance" and "not the updater" are both exit 1, but only the
# first names itself on stderr, so a changed updater is not mistaken for an unrelated PR (#3126).
unexpected_updater_stderr="$("${classifier}" \
  "platform" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" \
  "$(signed_skills_commit "${platform_skills_head}" "botantler-1[bot]" "185060876" "devantler")" \
  "${allowed_skills_owners}" 2>&1 >/dev/null)" || true
[[ "${unexpected_updater_stderr}" == *"platform updater PR with unexpected files or commit provenance"* ]] ||
  fail "an updater PR with unexpected provenance is indistinguishable from a non-updater PR: ${unexpected_updater_stderr}"
not_updater_stderr="$("${classifier}" \
  "platform" "app/botantler-1" "claude/not-the-updater" "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" "${platform_signed_commits}" \
  "${allowed_skills_owners}" 2>&1 >/dev/null)" || true
[[ -z "${not_updater_stderr}" ]] ||
  fail "a PR that is not the updater must not be reported as an unexpected updater: ${not_updater_stderr}"

# monorepo#4597: when `main` moves, the repository's recheck workflow refreshes every open updater PR
# through GitHub's update-branch API. That adds one GitHub-signed merge, authored by the updater App
# and committed by `web-flow` (agent-plugins#612 at a67a045a, whose first parent 336601bd read exit 3).
# A refreshed PR keeps the classification of the programmed head below the refresh; every lookalike
# of the merge keeps exit 1. The fixtures carry `parents`, which the survey's commit read now supplies.
refresh_head="a67a045ada3b6c9f1e2d4c5b6a7980f1e2d3c4b5"
refresh_base="7bf550685c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f"
# refresh_merge <sha> <first-parent> <head-ref> [jq edit] — the merge GitHub writes for update-branch.
refresh_merge() {
  jq -cn --arg sha "$1" --arg prev "$2" --arg base "${refresh_base}" \
    --arg m "Merge branch 'main' into $3" '{
    sha: $sha,
    author_login: "botantler-1[bot]",
    author_name: "botantler-1[bot]",
    author_email: "185060876+botantler-1[bot]@users.noreply.github.com",
    committer_login: "web-flow",
    committer_name: "GitHub",
    committer_email: "noreply@github.com",
    message: $m,
    verified: true,
    parents: [$prev, $base]
  } | '"${4:-.}"
}
# refreshed <commits-json> <merge-json>… — the list with the merges appended, dated like the rest.
refreshed() {
  local list="$1"
  shift
  printf '%s\n' "$@" | jq -s -c --argjson list "${list}" '$list + .' | with_commit_dates
}
refreshed_args=(agent-plugins app/botantler-1 "${per_skill_branch}" "${per_skill_title}" "${refresh_head}")
per_skill_refresh() { refresh_merge "${refresh_head}" "${per_skill_head}" "${per_skill_branch}" "${1:-.}"; }
refreshed_metadata_commits="$(refreshed "${signed_metadata_commits}" "$(per_skill_refresh)")"

# RED before #4597: this exact shape read exit 1 ("unexpected files or commit provenance").
expect_review_required "per-skill updater PR refreshed from main keeps its review path" \
  "${refreshed_args[@]}" "${signed_metadata_files}" "${refreshed_metadata_commits}"
refresh_note="$("${classifier}" "${refreshed_args[@]}" "${signed_metadata_files}" \
  "${refreshed_metadata_commits}" 2>&1 >/dev/null)" || true
[[ "${refresh_note}" == "programmed-bot-review-exemption: agent-plugins updater PR judged below 1 trailing base-refresh merge(s) from main" ]] ||
  fail "a refreshed updater PR does not say it was judged below its refresh: ${refresh_note}"
second_refresh_head="b67a045ada3b6c9f1e2d4c5b6a7980f1e2d3c4b5"
expect_review_required "per-skill updater PR refreshed twice keeps its review path" \
  agent-plugins app/botantler-1 "${per_skill_branch}" "${per_skill_title}" "${second_refresh_head}" \
  "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" "$(per_skill_refresh)" \
    "$(refresh_merge "${second_refresh_head}" "${refresh_head}" "${per_skill_branch}" \
      '.parents[1] = "8bf550685c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f"')")"

# Negative controls: each differs from the accepted refresh by one property and stays untrusted.
expect_review_gated "refresh merge whose signature GitHub did not verify" \
  "${refreshed_args[@]}" "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" "$(per_skill_refresh '.verified = false')")"
expect_review_gated "refresh merge without a reported signature verdict" \
  "${refreshed_args[@]}" "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" "$(per_skill_refresh 'del(.verified)')")"
expect_review_gated "refresh merge without reported parents" \
  "${refreshed_args[@]}" "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" "$(per_skill_refresh 'del(.parents)')")"
expect_review_gated "refresh merge whose second parent is the PR's own commit, not main" \
  "${refreshed_args[@]}" "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" \
    "$(per_skill_refresh '.parents[1] = "98c87eba2e84c1b96da4fd22e922c7bace4ecd7c"')")"
expect_review_gated "refresh merge whose first parent is not the commit before it" \
  "${refreshed_args[@]}" "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" \
    "$(per_skill_refresh '.parents[0] = "98c87eba2e84c1b96da4fd22e922c7bace4ecd7c"')")"
expect_review_gated "octopus merge with a third parent" \
  "${refreshed_args[@]}" "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" \
    "$(per_skill_refresh '.parents += ["9bf550685c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f"]')")"
expect_review_gated "refresh merge from a branch other than main" \
  "${refreshed_args[@]}" "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" \
    "$(per_skill_refresh ".message = \"Merge branch 'feature' into ${per_skill_branch}\"")")"
expect_review_gated "refresh merge into another head ref" \
  "${refreshed_args[@]}" "${signed_metadata_files}" \
  "$(refreshed "${signed_metadata_commits}" "$(per_skill_refresh '.message = "Merge branch '\''main'\'' into deps/other"')")"
for field in author_login author_name author_email committer_login committer_name committer_email; do
  expect_review_gated "refresh merge with incorrect ${field}" \
    "${refreshed_args[@]}" "${signed_metadata_files}" \
    "$(refreshed "${signed_metadata_commits}" "$(per_skill_refresh ".${field} = \"other\"")")"
done
expect_review_gated "refresh merge that brings a file the updater never writes" \
  "${refreshed_args[@]}" "$(jq -c '. + ["scripts/unrelated.sh"]' <<<"${signed_metadata_files}")" \
  "${refreshed_metadata_commits}"
# The note rests on the verdict it explains, so an untrusted result never carries it.
untrusted_refresh_stderr="$("${classifier}" "${refreshed_args[@]}" \
  "$(jq -c '. + ["scripts/unrelated.sh"]' <<<"${signed_metadata_files}")" \
  "${refreshed_metadata_commits}" 2>&1 >/dev/null)" || true
[[ "${untrusted_refresh_stderr}" == "programmed-bot-review-exemption: agent-plugins per-skill updater PR with unexpected files or commit provenance; treated as untrusted" ]] ||
  fail "an untrusted refreshed PR prints more than its untrusted note: ${untrusted_refresh_stderr}"
# main can move in the minute between the sync commit and its follow-up, leaving the merge in the
# middle. Only trailing merges are judged below, so that history fails closed.
expect_review_gated "refresh merge followed by another commit" \
  agent-plugins app/botantler-1 "${per_skill_branch}" "${per_skill_title}" "${per_skill_head}" \
  "${signed_metadata_files}" \
  "$(refreshed "$(jq -c '.[:1]' <<<"${signed_metadata_commits}")" \
    "$(refresh_merge "${refresh_head}" "98c87eba2e84c1b96da4fd22e922c7bace4ecd7c" "${per_skill_branch}")" \
    "$(jq -c '.[1]' <<<"${signed_metadata_commits}")")"
expect_review_gated "a refresh merge alone" \
  "${refreshed_args[@]}" "${signed_metadata_files}" "$(refreshed '[]' "$(per_skill_refresh)")"

# The single-commit consumer arms: platform keeps its exemption (0), and ksail keeps its review path
# for a merge either org App wrote (the refresh mints its own token, ADR 0020) but rejects a merge
# that any other App wrote.
expect_exempt "platform updater PR refreshed from main keeps its exemption" \
  "platform" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${refresh_head}" "${allowed_skills_files}" \
  "$(refreshed "${platform_signed_commits}" \
    "$(refresh_merge "${refresh_head}" "${platform_skills_head}" "deps/agent-skills-update")")" \
  "${allowed_skills_owners}"
expect_review_required "ksail updater PR refreshed by its own App keeps its review path" \
  "ksail" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${refresh_head}" "${ksail_skills_files}" \
  "$(refreshed "${ksail_signed_commits}" \
    "$(refresh_merge "${refresh_head}" "${ksail_skills_head}" "deps/agent-skills-update" \
      '.author_login = "botantler-1[bot]" | .author_name = "botantler-1[bot]"
       | .author_email = "185060876+botantler-1[bot]@users.noreply.github.com"')")" \
  "${ksail_skills_owners}"
expect_review_required "ksail updater PR refreshed by the other org App keeps its review path" \
  "ksail" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${refresh_head}" "${ksail_skills_files}" \
  "$(refreshed "${ksail_signed_commits}" \
    "$(refresh_merge "${refresh_head}" "${ksail_skills_head}" "deps/agent-skills-update" \
      '.author_login = "botantler-2[bot]" | .author_name = "botantler-2[bot]"
       | .author_email = "296234498+botantler-2[bot]@users.noreply.github.com"')")" \
  "${ksail_skills_owners}"
expect_review_gated "ksail updater PR refreshed by an App outside the pair" \
  "ksail" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${refresh_head}" "${ksail_skills_files}" \
  "$(refreshed "${ksail_signed_commits}" \
    "$(refresh_merge "${refresh_head}" "${ksail_skills_head}" "deps/agent-skills-update" \
      '.author_login = "botantler-3[bot]" | .author_name = "botantler-3[bot]"
       | .author_email = "296234499+botantler-3[bot]@users.noreply.github.com"')")" \
  "${ksail_skills_owners}"
expect_review_gated "ksail updater PR refreshed as the second App with the first App's numeric ID" \
  "ksail" "app/botantler-1" "deps/agent-skills-update" "chore(deps): update agent skills" \
  "${refresh_head}" "${ksail_skills_files}" \
  "$(refreshed "${ksail_signed_commits}" \
    "$(refresh_merge "${refresh_head}" "${ksail_skills_head}" "deps/agent-skills-update" \
      '.author_login = "botantler-2[bot]" | .author_name = "botantler-2[bot]"
       | .author_email = "185060876+botantler-2[bot]@users.noreply.github.com"')")" \
  "${ksail_skills_owners}"
expect_error_reason "parents not an array" \
  "commit[0].parents is not an array of 40-character lowercase hex SHAs" "" "${updater_args[@]}" \
  "$(jq -c '.[0].parents = "x"' <<<"${platform_signed_commits}")"
expect_error_reason "short parent" \
  "commit[0].parents is not an array of 40-character lowercase hex SHAs" "" "${updater_args[@]}" \
  "$(jq -c '.[0].parents = ["abc"]' <<<"${platform_signed_commits}")"

# The corroborator is what catches an upstream handover on a root we still allowlist, so a caller
# that omits it must NOT be handed the carve-out — a tripwire the caller may skip never fires.
expect_review_required \
  "an allowlisted skill with the corroborating map omitted entirely" \
  "ksail" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${ksail_skills_head}" \
  "${allowed_skills_files}" \
  "${ksail_skills_commits}"

expect_review_required \
  "KSail update touching a third-party skill" \
  "ksail" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${ksail_skills_head}" \
  "${ksail_skills_files}" \
  "${ksail_skills_commits}" \
  "${ksail_skills_owners:-}"

expect_review_required \
  "a third-party skill FORGING the suite upstream in its own frontmatter" \
  "ksail" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${ksail_skills_head}" \
  "${ksail_skills_files}" \
  "${ksail_skills_commits}" \
  "${forged_owner_claim}"

expect_review_required \
  "an allowlisted skill whose declared upstream has drifted" \
  "platform" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${platform_skills_head}" \
  "${allowed_skills_files}" \
  "${platform_skills_commits}" \
  "${drifted_owner_claim}"

expect_review_required \
  "an allowlisted skill claimed by a prefix-extended lookalike upstream" \
  "platform" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${platform_skills_head}" \
  "${allowed_skills_files}" \
  "${platform_skills_commits}" \
  "${lookalike_owner_claim}"

expect_review_required \
  "a batch mixing an allowlisted skill with a third-party one" \
  "ksail" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${ksail_skills_head}" \
  "${mixed_batch_files}" \
  "${ksail_skills_commits}" \
  "${allowed_skills_owners}"

expect_review_required \
  "an installed skill root absent from the allowlist" \
  "platform" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${platform_skills_head}" \
  "${platform_skills_files}" \
  "${platform_skills_commits}"

expect_review_required \
  "an allowlisted skill whose frontmatter was absent or unreadable" \
  "platform" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${platform_skills_head}" \
  "${allowed_skills_files}" \
  "${platform_skills_commits}" \
  '{".agents/skills/ways-of-working":null}'

expect_classifier_error \
  "agent-skills update with a malformed ownership map" \
  "platform" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${platform_skills_head}" \
  "${allowed_skills_files}" \
  "${platform_skills_commits}" \
  '[".agents/skills/ways-of-working"]'

# A malformed allowlist must fail closed rather than authorize. The classifier resolves the file
# relative to its own directory, so the fixture reproduces that layout exactly.
#
# ⚠️ Measured, so nobody over-credits these: with the corroborating map now REQUIRED, only the
# duplicate-root case is caught by the allowlist validation alone. Removing that validation leaves
# the other three still returning 3, because the map disagrees with the malformed row and catches
# them first. They are kept as behaviour regressions for the combined gate, not as proof of the
# parser — the parser's unique contribution is rejecting a duplicate root, which the map cannot see
# because `from_entries` silently keeps the last one and it agrees with the map.
expect_allowlist_rejects() {
  local name="$1" row="$2" tmp rc
  tmp="$(mktemp -d)"
  mkdir -p "${tmp}/scripts"
  cp "${classifier}" "${tmp}/scripts/"
  printf '%s\n' "${row}" >"${tmp}/skill-ownership-allowlist.tsv"
  # Pass a VALID corroborating map, so the only thing left to reject is the allowlist row itself.
  # Omitting it would make every case below pass for the missing-map reason instead.
  if "${tmp}/scripts/$(basename "${classifier}")" \
    "platform" "app/botantler-1" "deps/agent-skills-update" \
    "chore(deps): update agent skills" \
    "${platform_skills_head}" "${allowed_skills_files}" "${platform_skills_commits}" \
    "${allowed_skills_owners}"; then
    rm -rf "${tmp}"
    fail "malformed allowlist still granted the no-review carve-out: ${name}"
  else
    rc=$?
  fi
  rm -rf "${tmp}"
  [[ "${rc}" -eq 3 ]] ||
    fail "malformed allowlist did not take the review path: ${name} (exit ${rc})"
}

# Control: the same harness with a WELL-FORMED row must still authorize, or the four cases below
# would pass for the trivial reason that the relocated copy never works.
allowlist_control_tmp="$(mktemp -d)"
mkdir -p "${allowlist_control_tmp}/scripts"
cp "${classifier}" "${allowlist_control_tmp}/scripts/"
printf 'platform\t.agents/skills/ways-of-working\thttps://github.com/devantler-tech/agent-plugins\n' \
  >"${allowlist_control_tmp}/skill-ownership-allowlist.tsv"
"${allowlist_control_tmp}/scripts/$(basename "${classifier}")" \
  "platform" "app/botantler-1" "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${platform_skills_head}" "${allowed_skills_files}" "${platform_skills_commits}" \
  "${allowed_skills_owners}" ||
  fail "relocated-classifier control failed: a well-formed allowlist must still grant exit 0"
rm -rf "${allowlist_control_tmp}"

expect_allowlist_rejects "empty owner column" \
  "$(printf 'platform\t.agents/skills/ways-of-working\t')"
expect_allowlist_rejects "owner drifted to another upstream" \
  "$(printf 'platform\t.agents/skills/ways-of-working\thttps://github.com/github/awesome-copilot')"
expect_allowlist_rejects "root outside the installed-skill tree" \
  "$(printf 'platform\t.github/workflows\thttps://github.com/devantler-tech/agent-plugins')"
expect_allowlist_rejects "duplicate root" \
  "$(printf 'platform\t.agents/skills/ways-of-working\thttps://github.com/devantler-tech/agent-plugins\nplatform\t.agents/skills/ways-of-working\thttps://github.com/devantler-tech/agent-plugins')"

# The tap's own Cask bump PRs (homebrew-tap#2568) replace the GoReleaser and World at Ruin CD cask
# PRs (ksail#8394, world-at-ruin#1713), and their arms are gone. Exit 0 needs the App author, a
# `bump-<cask>-<version>` branch, the title naming the same Cask and version, exactly that Cask's
# file, and the one App-signed commit whose message is the title. Every negative control below
# differs from an exit-0 fixture by one property. A PR that claims to be a bump PR but fails one
# check says so on stderr, like the updater; one from another author is not a bump PR and is silent.
tap_bump_note='programmed-bot-review-exemption: homebrew-tap Cask bump PR with an unexpected branch, title, files or commit provenance; treated as untrusted'
expect_tap_bump() { # expect_tap_bump <name> <want-rc> <want-stderr> <classifier args...>
  local name="$1" want_rc="$2" want_err="$3" rc err out
  shift 3
  if classifier_rc "tap Cask bump: ${name}" "$@"; then rc=0; else rc=$?; fi
  [[ "${rc}" -eq "${want_rc}" ]] || fail "tap Cask bump ${name}: exit ${rc}, want ${want_rc}"
  err="$("${classifier}" "$@" 2>&1 >/dev/null)" || true
  [[ "${err}" == "${want_err}" ]] || fail "tap Cask bump ${name}: stderr '${err}', want '${want_err}'"
  out="$("${classifier}" "$@" 2>/dev/null)" || true
  [[ -z "${out}" ]] || fail "tap Cask bump ${name}: wrote stdout '${out}'"
}
ksail_cask='["Casks/ksail.rb"]'

expect_tap_bump "ksail" 0 "" "${ksail_bump_args[@]}" "${ksail_cask}" "${ksail_bump_commits}"
expect_tap_bump "ksail-desktop" 0 "" \
  homebrew-tap app/botantler-1 bump-ksail-desktop-7.213.44 "chore(cask): update ksail-desktop to v7.213.44" \
  "${tap_bump_head}" '["Casks/ksail-desktop.rb"]' "$(tap_bump_commits ksail-desktop 7.213.44)"
expect_tap_bump "world-at-ruin" 0 "" \
  homebrew-tap app/botantler-1 bump-world-at-ruin-0.172.5 "chore(cask): update world-at-ruin to v0.172.5" \
  "${tap_bump_head}" '["Casks/world-at-ruin.rb"]' "$(tap_bump_commits world-at-ruin 0.172.5)"
# Since homebrew-tap#2575 the KSail CLI and desktop Casks bump together in one PR (monorepo#5117).
combined_title="chore(cask): update KSail CLI and desktop to v7.213.44"
combined_commits="$(jq -c --arg m "${combined_title}" '.[0].message = $m' <<<"${ksail_bump_commits}")"
combined_casks='["Casks/ksail-desktop.rb","Casks/ksail.rb"]'
expect_tap_bump "KSail CLI and desktop together" 0 "" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "${combined_title}" \
  "${tap_bump_head}" "${combined_casks}" "${combined_commits}"
expect_tap_bump "combined title changing only the CLI Cask" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "${combined_title}" \
  "${tap_bump_head}" "${ksail_cask}" "${combined_commits}"
expect_tap_bump "combined title with an extra file" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "${combined_title}" \
  "${tap_bump_head}" '["Casks/ksail-desktop.rb","Casks/ksail.rb","README.md"]' "${combined_commits}"
expect_tap_bump "combined title from the desktop Cask's branch" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-desktop-7.213.44 "${combined_title}" \
  "${tap_bump_head}" "${combined_casks}" "${combined_commits}"
expect_tap_bump "combined title naming another version than its branch" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.45 "${combined_title}" \
  "${tap_bump_head}" "${combined_casks}" "${combined_commits}"
expect_tap_bump "combined bump whose commit message is not the title" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "${combined_title}" \
  "${tap_bump_head}" "${combined_casks}" "${ksail_bump_commits}"
expect_tap_bump "combined bump GitHub did not sign" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "${combined_title}" \
  "${tap_bump_head}" "${combined_casks}" "$(jq -c '.[0].verified = false' <<<"${combined_commits}")"
# GitHub's API default names the authenticated App as committer; only GitHub's signature can make
# that commit verified, as it does for the `web-flow` form.
expect_tap_bump "commit the App itself committed" 0 "" "${ksail_bump_args[@]}" "${ksail_cask}" \
  "$(jq -c '.[0].committer_login = .[0].author_login | .[0].committer_name = .[0].author_name
    | .[0].committer_email = .[0].author_email' <<<"${ksail_bump_commits}")"
# A refresh from main through the update-branch API, requested with the same App's token, is judged
# below like the updater's (monorepo#4597), and the verdict says so.
tap_refresh_merge="$(refresh_merge "${refresh_head}" "${tap_bump_head}" bump-ksail-7.213.44)"
expect_tap_bump "refreshed from main by the App" 0 \
  "programmed-bot-review-exemption: homebrew-tap updater PR judged below 1 trailing base-refresh merge(s) from main" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail to v7.213.44" \
  "${refresh_head}" "${ksail_cask}" "$(refreshed "${ksail_bump_commits}" "${tap_refresh_merge}")"

# The workflow's broker token comes from either org App (ADR 0020), and a re-run may write the
# commit with the other App than the one that opened the PR.
tap_bump_by_second_app="$(jq -c '.[0].author_login = "botantler-2[bot]" | .[0].author_name = "botantler-2[bot]"
  | .[0].author_email = "296234498+botantler-2[bot]@users.noreply.github.com"' <<<"${ksail_bump_commits}")"
expect_tap_bump "opened and signed by the second App" 0 "" \
  homebrew-tap app/botantler-2 "${ksail_bump_args[@]:2}" "${ksail_cask}" "${tap_bump_by_second_app}"
expect_tap_bump "opened by the first App, signed by the second" 0 "" \
  "${ksail_bump_args[@]}" "${ksail_cask}" "${tap_bump_by_second_app}"
expect_tap_bump "opened by the second App, signed by the first" 0 "" \
  homebrew-tap app/botantler-2 "${ksail_bump_args[@]:2}" "${ksail_cask}" "${ksail_bump_commits}"
expect_tap_bump "KSail CLI and desktop together from the second App" 0 "" \
  homebrew-tap app/botantler-2 bump-ksail-7.213.44 "${combined_title}" \
  "${tap_bump_head}" "${combined_casks}" \
  "$(jq -c --arg m "${combined_title}" '.[0].message = $m' <<<"${tap_bump_by_second_app}")"
expect_tap_bump "commit the second App itself committed" 0 "" "${ksail_bump_args[@]}" "${ksail_cask}" \
  "$(jq -c '.[0].committer_login = .[0].author_login | .[0].committer_name = .[0].author_name
    | .[0].committer_email = .[0].author_email' <<<"${tap_bump_by_second_app}")"
expect_tap_bump "refreshed from main by the second App" 0 \
  "programmed-bot-review-exemption: homebrew-tap updater PR judged below 1 trailing base-refresh merge(s) from main" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail to v7.213.44" \
  "${refresh_head}" "${ksail_cask}" \
  "$(refreshed "${ksail_bump_commits}" "$(refresh_merge "${refresh_head}" "${tap_bump_head}" bump-ksail-7.213.44 \
    '.author_login = "botantler-2[bot]" | .author_name = "botantler-2[bot]" | .author_email = "296234498+botantler-2[bot]@users.noreply.github.com"')")"
# One API call writes the commit with one token, so its committer cannot be the other App.
expect_tap_bump "a commit the second App authored and the first committed" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" "${ksail_cask}" \
  "$(jq -c '.[0].committer_login = "botantler-1[bot]" | .[0].committer_name = "botantler-1[bot]"
    | .[0].committer_email = "185060876+botantler-1[bot]@users.noreply.github.com"' <<<"${tap_bump_by_second_app}")"
expect_tap_bump "a commit from the second App's login with the first App's numeric ID" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" "${ksail_cask}" \
  "$(jq -c '.[0].author_email = "185060876+botantler-2[bot]@users.noreply.github.com"' <<<"${tap_bump_by_second_app}")"
expect_tap_bump "a commit from an App outside the pair" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" "${ksail_cask}" \
  "$(jq -c '.[0].author_login = "botantler-3[bot]" | .[0].author_name = "botantler-3[bot]"
    | .[0].author_email = "296234499+botantler-3[bot]@users.noreply.github.com"' <<<"${ksail_bump_commits}")"
# Wrong author: the same PR from anyone but the two Apps is not a bump PR at all.
for tap_author in devantler app/botantler-3 app/botantler app/Botantler-2 botantler-1 "botantler-1[bot]" \
  botantler-2 "botantler-2[bot]"; do
  expect_tap_bump "from ${tap_author}" 1 "" \
    homebrew-tap "${tap_author}" "${ksail_bump_args[@]:2}" "${ksail_cask}" "${ksail_bump_commits}"
done
# Wrong branch/title pairing: the title must name the branch's Cask and version.
expect_tap_bump "title naming another Cask than its branch" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail-desktop to v7.213.44" \
  "${tap_bump_head}" "${ksail_cask}" \
  "$(jq -c '.[0].message = "chore(cask): update ksail-desktop to v7.213.44"' <<<"${ksail_bump_commits}")"
expect_tap_bump "title naming another version than its branch" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail to v7.213.45" \
  "${tap_bump_head}" "${ksail_cask}" \
  "$(jq -c '.[0].message = "chore(cask): update ksail to v7.213.45"' <<<"${ksail_bump_commits}")"
expect_tap_bump "title without the v before its version" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail to 7.213.44" \
  "${tap_bump_head}" "${ksail_cask}" \
  "$(jq -c '.[0].message = "chore(cask): update ksail to 7.213.44"' <<<"${ksail_bump_commits}")"
expect_tap_bump "bump-shaped title from another branch" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 feature/ksail "${ksail_bump_args[@]:3}" "${ksail_cask}" "${ksail_bump_commits}"
expect_tap_bump "branch naming a Cask the tap does not bump" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-other-7.213.44 "chore(cask): update other to v7.213.44" \
  "${tap_bump_head}" '["Casks/other.rb"]' \
  "$(jq -c '.[0].message = "chore(cask): update other to v7.213.44"' <<<"${ksail_bump_commits}")"
# Files: exactly the branch's Cask.
expect_tap_bump "an extra file" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" '["Casks/ksail.rb","README.md"]' "${ksail_bump_commits}"
expect_tap_bump "another Cask's file" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" '["Casks/ksail-desktop.rb"]' "${ksail_bump_commits}"
expect_tap_bump "no file" 1 "${tap_bump_note}" "${ksail_bump_args[@]}" '[]' "${ksail_bump_commits}"
# Commits: the workflow's one signed commit, and nothing after it but a refresh from main.
tap_adapted_head="3a2b1c0d9e8f7a6b5c4d3e2f1a0b9c8d7e6f5a4b"
expect_tap_bump "a second, hand-made commit" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail to v7.213.44" \
  "${tap_adapted_head}" "${ksail_cask}" \
  "$(jq -c --arg head "${tap_adapted_head}" '. + [{sha: $head,
    author_login: "devantler", author_name: "Nikolai Emil Damm", author_email: "26203420+devantler@users.noreply.github.com",
    author_date: "2026-07-18T09:20:00Z", committer_login: "devantler", committer_name: "Nikolai Emil Damm",
    committer_email: "26203420+devantler@users.noreply.github.com", committer_date: "2026-07-18T09:20:00Z",
    message: "fix(cask): correct the sha256 by hand", verified: true, parents: [.[0].sha]}]' <<<"${ksail_bump_commits}")"
expect_tap_bump "a second commit the App wrote" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail to v7.213.44" \
  "${tap_adapted_head}" "${ksail_cask}" \
  "$(jq -c --arg head "${tap_adapted_head}" '. + [.[0] + {sha: $head, parents: [.[0].sha]}]' <<<"${ksail_bump_commits}")"
expect_tap_bump "a commit GitHub did not sign" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" "${ksail_cask}" "$(jq -c '.[0].verified = false' <<<"${ksail_bump_commits}")"
expect_tap_bump "a commit without a reported signature verdict" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" "${ksail_cask}" "$(jq -c 'del(.[0].verified)' <<<"${ksail_bump_commits}")"
expect_tap_bump "a commit whose message is not the title" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" "${ksail_cask}" \
  "$(jq -c '.[0].message = "chore(cask): update ksail to v7.213.44 and more"' <<<"${ksail_bump_commits}")"
for tap_field in author_login author_name author_email committer_login committer_name committer_email; do
  expect_tap_bump "a commit with another ${tap_field}" 1 "${tap_bump_note}" \
    "${ksail_bump_args[@]}" "${ksail_cask}" \
    "$(jq -c --arg f "${tap_field}" '.[0][$f] = "other"' <<<"${ksail_bump_commits}")"
done
expect_tap_bump "a commit from the App's login with another numeric ID" 1 "${tap_bump_note}" \
  "${ksail_bump_args[@]}" "${ksail_cask}" \
  "$(jq -c '.[0].author_email = "1+botantler-1[bot]@users.noreply.github.com"' <<<"${ksail_bump_commits}")"
expect_tap_bump "refreshed from main by the maintainer" 1 "${tap_bump_note}" \
  homebrew-tap app/botantler-1 bump-ksail-7.213.44 "chore(cask): update ksail to v7.213.44" \
  "${refresh_head}" "${ksail_cask}" \
  "$(refreshed "${ksail_bump_commits}" "$(refresh_merge "${refresh_head}" "${tap_bump_head}" bump-ksail-7.213.44 \
    '.author_login = "devantler" | .author_name = "devantler" | .author_email = "26203420+devantler@users.noreply.github.com"')")"
# Non-semver versions: the workflow refuses anything but digits and dots, so a prerelease, a `v`
# in the branch, or a word is not its output even when branch, title and commit agree.
for tap_version in 7.213.44-rc.1 v7.213.44 latest 7.213.; do
  expect_tap_bump "version ${tap_version}" 1 "${tap_bump_note}" \
    homebrew-tap app/botantler-1 "bump-ksail-${tap_version}" "chore(cask): update ksail to v${tap_version}" \
    "${tap_bump_head}" "${ksail_cask}" \
    "$(jq -c --arg m "chore(cask): update ksail to v${tap_version}" '.[0].message = $m' <<<"${ksail_bump_commits}")"
done

# Schema, on the bump fixture: a login the caller did not coalesce (#2864) and a commit without its
# raw date pair (#2291) are invalid input, never a verdict about a PR the arm never examined.
expect_classifier_error "tap Cask bump commit whose committer login is null" \
  "${ksail_bump_args[@]}" "${ksail_cask}" "$(jq -c '.[0].committer_login = null' <<<"${ksail_bump_commits}")"
expect_classifier_error "tap Cask bump payload missing the commit date pair" \
  "${ksail_bump_args[@]}" "${ksail_cask}" "$(jq -c 'map(del(.author_date, .committer_date))' <<<"${ksail_bump_commits}")"

# These historical identity variants remain untrusted along with the formerly exact signed
# shape. Retiring the publisher removes the exemption rather than admitting a replacement identity
# or preserving a dormant bypass (#4523).
expect_review_gated "KSail plugin release without the verified field" "devantler-tech/ksail" \
  "${ksail_args[@]:1}" "$(jq -c 'map(del(.verified))' <<<"${ksail_commits}")"
expect_review_gated "KSail plugin release GitHub did not sign" "devantler-tech/ksail" "${ksail_args[@]:1}" \
  "$(jq -c 'map(.verified = false)' <<<"${ksail_commits}")"
for ksail_field in author_login author_name author_email committer_login committer_name committer_email; do
  expect_review_gated "KSail plugin release with a different ${ksail_field}" "devantler-tech/ksail" \
    "${ksail_args[@]:1}" "$(jq -c --arg f "${ksail_field}" 'map(.[$f] = "x" + .[$f])' <<<"${ksail_commits}")"
done
expect_review_gated "KSail plugin release from an unprefixed noreply address" "devantler-tech/ksail" \
  "${ksail_args[@]:1}" \
  "$(jq -c 'map(.author_email = "botantler-1[bot]@users.noreply.github.com")' <<<"${ksail_commits}")"
expect_review_gated "KSail plugin release the bot committed itself" "devantler-tech/ksail" "${ksail_args[@]:1}" \
  "$(jq -c 'map(.committer_login = .author_login | .committer_name = .author_name
    | .committer_email = .author_email)' <<<"${ksail_commits}")"
expect_review_gated "KSail plugin release from the retired devantler-tech-bot identity" "devantler-tech/ksail" \
  "${ksail_args[@]:1}" \
  "$(jq -c 'map(.author_login = "" | .author_name = "devantler-tech-bot[bot]"
    | .author_email = "devantler-tech-bot[bot]@users.noreply.github.com" | .committer_login = ""
    | .committer_name = "devantler-tech-bot[bot]"
    | .committer_email = "devantler-tech-bot[bot]@users.noreply.github.com")' <<<"${ksail_commits}")"

# The schema requires both raw commit dates (#2291), so the surveyor must be told to carry the pair,
# or every classification it runs fails closed with exit 2. Naming the output fields is not enough on
# its own: both values must come from the raw commit object, so the source paths are asserted too.
grep -Fq 'author_date' "${surveyor}" ||
  fail "surveyor commit normalization does not carry author_date"
grep -Fq 'committer_date' "${surveyor}" ||
  fail "surveyor commit normalization does not carry committer_date"
grep -Fq '.commit.author.date' "${surveyor}" ||
  fail "surveyor does not source author_date from the raw commit object"
grep -Fq '.commit.committer.date' "${surveyor}" ||
  fail "surveyor does not source committer_date from the raw commit object"

expect_review_gated \
  "agent-skills updater lookalike from the wrong actor" \
  "agent-plugins" \
  "app/fixture-agent" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${agent_plugins_skills_head}" \
  "${agent_plugins_skills_files}" \
  "${agent_plugins_skills_commits}"

expect_review_gated \
  "agent-skills updater lookalike from the wrong branch" \
  "agent-plugins" \
  "app/botantler-1" \
  "feature/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${agent_plugins_skills_head}" \
  "${agent_plugins_skills_files}" \
  "${agent_plugins_skills_commits}"

expect_review_gated \
  "agent-skills updater carrying a non-generated file" \
  "agent-plugins" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${agent_plugins_skills_head}" \
  '["README.md","plugins/github/skills/gh-stack/SKILL.md"]' \
  "${agent_plugins_skills_commits}"

expect_review_gated \
  "agent-skills updater carrying a human adaptation commit" \
  "agent-plugins" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${adapted_agent_skills_head}" \
  "${agent_plugins_skills_files}" \
  "${adapted_agent_skills_commits}"

expect_review_gated \
  "agent-skills updater carrying two otherwise compliant commits" \
  "agent-plugins" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${multi_agent_skills_head}" \
  "${agent_plugins_skills_files}" \
  "${multi_agent_skills_commits}"

expect_review_gated \
  "agent-skills updater shape in an unapproved repository" \
  "unlisted-source-fixture" \
  "app/botantler-1" \
  "deps/agent-skills-update" \
  "chore(deps): update agent skills" \
  "${agent_plugins_skills_head}" \
  "${agent_plugins_skills_files}" \
  "${agent_plugins_skills_commits}"

expect_not_release_exempt \
  "Platform Renovate KSail bump" \
  "platform" \
  "app/renovate" \
  "renovate/ksail" \
  "chore(deps): update dependency devantler-tech/ksail to v7.172.1" \
  "${platform_head}" \
  '[".github/actions/deploy-prod/action.yml",".github/workflows/ci.yaml",".github/workflows/dr-rebuild.yaml","k8s/bases/infrastructure/controllers/ksail-operator/helm-release.yaml"]' \
  "${platform_commits}"

expect_not_release_exempt \
  "lookalike KSail release from the wrong actor" \
  "ksail" \
  "app/renovate" \
  "chore/copilot-plugin-v7.192.11" \
  "chore(copilot-plugin): release v7.192.11" \
  "${ksail_head}" \
  "${ksail_files}" \
  "${ksail_commits}"

expect_review_gated \
  "bare botantler-1 alias is not an API identity" \
  "ksail" \
  "botantler-1" \
  "chore/copilot-plugin-v7.192.11" \
  "chore(copilot-plugin): release v7.192.11" \
  "${ksail_head}" \
  "${ksail_files}" \
  "${ksail_commits}"

expect_review_gated \
  "KSail release with a human adaptation commit" \
  "ksail" \
  "app/botantler-1" \
  "chore/copilot-plugin-v7.192.11" \
  "chore(copilot-plugin): release v7.192.11" \
  "${adapted_ksail_head}" \
  "${ksail_files}" \
  "${adapted_ksail_commits}"

expect_classifier_error \
  "stale commit list does not reach the supplied head" \
  "ksail" \
  "app/botantler-1" \
  "chore/copilot-plugin-v7.192.11" \
  "chore(copilot-plugin): release v7.192.11" \
  "4444444444444444444444444444444444444444" \
  "${ksail_files}" \
  "${ksail_commits}"

expect_classifier_error \
  "malformed commit provenance" \
  "ksail" \
  "app/botantler-1" \
  "chore/copilot-plugin-v7.192.11" \
  "chore(copilot-plugin): release v7.192.11" \
  "${ksail_head}" \
  "${ksail_files}" \
  'not-json'

# Claim visibility follows every registry entry, independent of the provider count or names.
# Assignment capability is verified per instance; it is never inferred from a provider label.
grep -Fq 'namespaces in the consumer instance registry' "${surveyor}" ||
  fail "surveyor claim scan does not resolve all registered namespaces"
grep -Fq "An unreadable or invalid registry leaves claim coverage \`QUERY-UNKNOWN\`" "${surveyor}" ||
  fail "surveyor treats an unreadable registry as an empty claim set"
grep -Fq '<registered-namespace>/*-<issue>' "${surveyor}" ||
  fail "surveyor CLAIMED matching does not cover each registered namespace"
grep -Fq 'or a legacy normalised stem under any registered' "${surveyor}" ||
  fail "surveyor drops legacy branch claims from a registered namespace"
grep -Fq 'Do not gate this scan on assignees' "${surveyor}" ||
  fail "surveyor claim-branch scan hides instances without assignment capability"
grep -Fq "require BOTH the registered writer's assignment and its" "${surveyor}" ||
  fail "surveyor permits an assignment-capable fallback without the registered writer and branch"
grep -Fq 'Instances with verified assignment unavailability' "${surveyor}" ||
  fail "surveyor lacks a capability-verified branch-only fallback"
grep -Fq 'an assumed provider limitation' "${surveyor}" ||
  fail "surveyor permits provider assumptions to replace assignment-capability evidence"
grep -Fq 'assignee=none(verified-unavailable), claim=branch:<name>' "${surveyor}" ||
  fail "surveyor CLAIMED digest cannot emit verified branch-only claims"
grep -Fq "Missing identity or clock evidence is \`QUERY-UNKNOWN\`" "${surveyor}" ||
  fail "surveyor clears claims without identity or lease-clock evidence"
grep -Fq 'commit.committer.date' "${surveyor}" ||
  fail "surveyor does not read the shared tip lease clock"
grep -Fq 'claim=agent-claim/<issue>@<sha>@<age>' "${surveyor}" ||
  fail "surveyor CLAIMED grammar cannot emit a live shared tip"
grep -Fq 'shared tip alone is enough' "${surveyor}" ||
  fail "surveyor still requires a lane branch before recognizing a shared claim"
# shellcheck disable=SC2016 # literal ownership-token command in the procedure contract
grep -Fq '`.claude/scripts/agent-claim.sh retire <issue> "$claim_sha" --repo-dir <product-path>`' "${maintenance_skill}" ||
  fail "the delivery procedure does not retire the exact claim SHA with the repository-qualified helper"
# Keep the API transport beside the delivery claim commands. The kagent lane cannot use
# the git transport because its sandbox has no signing key (monorepo#5039).
delivery_claim_step="$(awk '
  /^7[.] \*\*Resolve the next issue by the ladder\*\*/ { in_step = 1 }
  in_step && /^8[.] \*\*Capture new finds as issues\*\*/ { complete = 1; exit }
  in_step { print }
  END { if (!complete) exit 1 }
' "${maintenance_skill}")" ||
  fail "could not extract the delivery claim step from the portfolio-maintenance skill (#5039)"
# shellcheck disable=SC2016 # literal backticks in the Markdown instruction
grep -Fq 'The kagent lane writes `--transport api --repo <owner>/<repo>` in' <<<"${delivery_claim_step}" ||
  fail "the delivery claim step does not name the kagent lane's API claim transport (#5039)"

# Same-repo PR-body claim filter (#2250) — echoed at every site that tells a run how to decide
# "no open PR". `-R` scopes the PR *list* to this repo, but a body can still name a foreign
# `owner/repo#<issue>`, which is not a claim on this repo's issue; counting it hides the oldest
# actionable issue behind an unrelated PR.
grep -Fq "foreign \`owner/repo#<issue>\`" "${constitution}" ||
  fail "constitution missing same-repo PR-body claim filter (#2250)"
grep -Fq "foreign \`owner/repo#<issue>\`" "${maintenance_skill}" ||
  fail "portfolio-maintenance missing same-repo PR-body claim filter (#2250)"
grep -Fq "foreign \`owner/repo#N\`" "${product_engineering_skill}" ||
  fail "product-engineering missing same-repo body-ref echo (#2250)"
grep -Fq "foreign \`owner/repo#<issue>\`" "${surveyor}" ||
  fail "surveyor missing same-repo PR-body claim filter (#2250)"
grep -Fq "foreign \`owner/repo#<issue>\`" "${monorepo_skill}" ||
  fail "monorepo card missing same-repo body-ref echo (#2250)"
# The exclusion alone is only HALF the rule, and pinning only that half lets an edit drop the
# positive clause while this block stays green — leaving a filter that rejects valid local claims,
# which stalls the queue in the same way the foreign hit does. The constitution is where the full
# rule is stated, so both halves are pinned there: the accepted forms, and the "not SOLELY foreign"
# qualifier that keeps a body naming both repos a valid local claim.
# shellcheck disable=SC2016 # literal Markdown code spans; expansion is intentionally disabled
grep -Fq '`Fixes`/`Closes`/`Resolves #<issue>`' "${constitution}" ||
  fail "constitution does not enumerate the accepted same-repo reference forms (#2250)"
# shellcheck disable=SC2016
grep -Fq 'solely a foreign `owner/repo#<issue>`' "${constitution}" ||
  fail "constitution drops the not-SOLELY-foreign qualifier, so a body naming both repos is rejected (#2250)"

# Lane-branch discovery still runs alongside number resolution. The cross-lane race is decided on the
# shared `agent-claim/<issue>` tip, but lane branches remain one of the four pre-selection signals —
# and a branch predating the numbering rule ends in its description, matching no `-<issue>` anchor.
# A number-only scan therefore reports "no claim" over a live legacy claim branch: the #96 collision.
grep -Fq 'Number resolution does NOT subsume the legacy stem' "${surveyor}" ||
  fail "surveyor does not require the legacy stem pass alongside number resolution (#2250)"

# Candidate-scoped clearance must have a producer grammar, and bounded survey continuation must
# advance past already classified or named-blocker rows without trusting stale head state.
grep -Fq 'QUERY-UNKNOWN <repo> #<n> — failed=<component>:<reason>' "${surveyor}" ||
  fail "surveyor cannot emit a candidate-identifying failed-join row"
grep -Fq 'SHARD-CURSOR next=' "${surveyor}" ||
  fail "surveyor does not emit resumable shard state"
grep -Fq 'filter the explicitly supplied classified set before selecting the next eight' "${surveyor}" ||
  fail "surveyor can restart at the same first shard indefinitely"
grep -Fq 'invalidate the supplied state and restart at the earliest changed candidate' "${surveyor}" ||
  fail "surveyor can skip a candidate after its recorded head changes"
grep -Fq 'verified closed or merged is pruned from the supplied set' "${surveyor}" ||
  fail "surveyor treats a terminal candidate as cursor corruption and restarts completed shards"

# Behavioural continuation fixture: an unchanged ten-candidate queue must select disjoint shards,
# not merely carry words such as cursor or classified in the contract.
stable_queue=(repo#1 repo#2 repo#3 repo#4 repo#5 repo#6 repo#7 repo#8 repo#9 repo#10)
first_shard=("${stable_queue[@]:0:8}")
classified=" ${first_shard[*]} "
second_shard=()
for candidate in "${stable_queue[@]}"; do
  case "${classified}" in
  *" ${candidate} "*) continue ;;
  esac
  second_shard+=("${candidate}")
  [ "${#second_shard[@]}" -eq 8 ] && break
done
[ "${first_shard[*]}" = 'repo#1 repo#2 repo#3 repo#4 repo#5 repo#6 repo#7 repo#8' ] ||
  fail "continuation fixture selected an unexpected first shard"
[ "${second_shard[*]}" = 'repo#9 repo#10' ] ||
  fail "continuation fixture repeated classified candidates instead of advancing"

# monorepo#2482 — every agent instance reviews as `devantler`, so an `rd=` rule keyed on the login
# alone reports a sibling instance's own superseded CHANGES_REQUESTED as a permanent human gate and
# parks a finished PR. Measured live on monorepo#2432: a disclosed agent review blocked the PR for
# 3 days. Assert the classifier, BOTH digest-grammar sites, and the fail-closed direction.
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq 'A `devantler` CHANGES_REQUESTED is not self-evidently human' "${surveyor}" ||
  fail "surveyor still treats a devantler CHANGES_REQUESTED as self-evidently human"
# The sender-marker fallback is the branch a login-only rule drops, and the 843rd measured 71
# sibling comments in exactly that undisclosed shape — so it is the COMMON case, not a corner.
grep -Fq 'first-person automation sender marker naming an agent instance as the SENDER' "${surveyor}" ||
  fail "surveyor rd= classification omits the sibling sender-marker fallback"
# shellcheck disable=SC2016
grep -Fq 'rd=CHANGES_REQUESTED:agent(<author>)@<sha>' "${surveyor}" ||
  fail "surveyor cannot report an agent-authored CHANGES_REQUESTED distinctly"
# shellcheck disable=SC2016
grep -Fq 'rd=CHANGES_REQUESTED:human(<author>)@<sha>' "${surveyor}" ||
  fail "surveyor cannot report a human-authored CHANGES_REQUESTED distinctly"
# ANCHORING is load-bearing, not stylistic: the maintainer routinely quotes an agent's disclosed
# text when replying to it, so an "appears anywhere in the body" match would classify HIS review as
# agent output and route it to the dismissal path — the exact loss the fail-closed rule below is
# meant to prevent. Both files must require the marker at the START of the body.
grep -Fq 'first line only, never merely' "${surveyor}" ||
  fail "surveyor matches the disclosure anywhere in the body, so quoted agent text misclassifies a human review"
grep -Fq 'anywhere later is quoted material and classifies nothing' "${surveyor}" ||
  fail "surveyor does not state that a non-leading disclosure classifies nothing"
grep -Fq 'begins with** the structural' "${constitution}" ||
  fail "constitution matches the disclosure anywhere in the body rather than at the start"
grep -Fq 'a disclosure merely appearing somewhere inside it classifies' "${constitution}" ||
  fail "constitution does not anchor both agent-authorship branches at the start of the body"
# Fail closed: discarding the maintainer's own control signal is the worse of the two errors.
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq '**Ambiguity resolves to `human`.**' "${surveyor}" ||
  fail "surveyor does not resolve CHANGES_REQUESTED authorship ambiguity to human"
# ...but failing closed must NOT re-break the structural match: an unfamiliar actor word after the
# canonical prefix is still own-output (contract → Untrusted input), which a naive "anything unusual
# is human" reading would invert.
grep -Fq 'the prefix match stays **actor-word-agnostic**' "${surveyor}" ||
  fail "surveyor ambiguity rule overrides the actor-word-agnostic structural prefix match"
# Staleness is what makes a dismissal safe. Without it the classifier discards a sibling's LIVE
# current-head finding — the same class of loss the CodeRabbit rule already guards with
# "none is at the current head".
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
grep -Fq '`coderabbitai[bot]` and agent-authored `devantler`), **none** is at the current head' "${surveyor}" ||
  fail "surveyor STALE-AGENT-DISMISSAL lacks the current-head staleness precondition"
grep -Fq 'An agent-authored block AT the current head is ordinary NEEDS-FIX feedback' "${surveyor}" ||
  fail "surveyor does not route a current-head agent finding to NEEDS-FIX"
# The sweep sentence must carry the qualifier too, or the rule reintroduces the login-only form
# it replaces (partial propagation: the classifier is fixed while its producer still emits the
# unqualified token, so the orchestrator never receives the distinction).
# shellcheck disable=SC2016
grep -Fq 'a **bot** reviewer keeps the plain' "${surveyor}" ||
  fail "surveyor does not keep a plain author form for bot reviewers at the sweep step"
# A mixed stale set (one CodeRabbit block + one agent block) satisfies NEITHER per-author class, so
# without a shared precondition set the PR parks forever — the failure this whole rule removes.
grep -Fq 'share ONE precondition set' "${surveyor}" ||
  fail "surveyor leaves a mixed CodeRabbit+agent stale block set unclassifiable, so it parks forever"
grep -Fq 'stale blocks still qualifies' "${constitution}" ||
  fail "constitution leaves a mixed non-human stale block set unclassifiable"
# Dismissal is ALWAYS the maintainer's — draft or promoted. This is not stylistic: an autonomous
# draft-dismissal path falsifies the failure-direction claim, because a maintainer review whose first
# line imitates the PUBLIC marker would then be discarded outright rather than merely parked.
grep -Fq 'ALWAYS the maintainer one-click — never an autonomous dismissal' "${surveyor}" ||
  fail "surveyor permits an autonomous dismissal, which lets an imitated marker discard a human review"
grep -Fq 'Do not reintroduce' "${surveyor}" ||
  fail "surveyor does not tie the autonomous-dismissal ban to the marker's forgeability"
grep -Fq 'Classifying is the surveyor' "${surveyor}" ||
  fail "surveyor does not separate classifying from mutating"

# Ownership must not be decided at the SET level either. Measured 2026-08-08: every per-PR row was
# correctly tagged OWNERSHIP-UNVERIFIED while the digest still asserted "Zero random-slug branches ->
# no maintainer-interactive PRs in the set" over a set containing platform#2985, which IS interactive.
# The aggregate is the worse form: it invites skipping the creation-record test for every devantler PR
# at once, and what that enables is driving or merging the maintainer's own work.
grep -Fq 'A lane-level ownership claim is the same assertion as a per-PR one, and is equally forbidden.' "${surveyor}" ||
  fail "surveyor bans only per-PR ownership assertions, so a set-level ownership claim stays allowed"
grep -Fq 'never emit a set-level claim that the maintainer-interactive class is empty' "${surveyor}" ||
  fail "surveyor may still report the maintainer-interactive class as empty"
# ...and the branch-shape hint must carry its own measured counterexample, or a reader re-derives
# "no random slug therefore routine-owned" from the hint itself.
grep -Fq 'the absence of a random slug is **not** evidence the PR is the routine' "${surveyor}" ||
  fail "surveyor still lets a missing random slug read as evidence of routine ownership"
grep -Fq 'The dismissal itself is always the' "${constitution}" ||
  fail "constitution lets the engineer dismiss a review autonomously"
# The motivating case is a `devantler`-authored PR, which reports on the OWNERSHIP-UNVERIFIED row —
# so the classification must exist THERE, or the orchestrator never receives it for its own PRs.
grep -Fq 'stale_dismissal=<STALE-CR-DISMISSAL|STALE-AGENT-DISMISSAL|none>' "${surveyor}" ||
  fail "the devantler PR row cannot carry the stale-dismissal classification"
# One precondition set, stated once. Two paragraphs disagreeing made the mixed case decidable two ways.
grep -Fq 'review on the PR is NON-HUMAN' "${surveyor}" ||
  fail "the CodeRabbit paragraph still carries a CodeRabbit-only precondition that contradicts the union"
# ...and the PRECONDITION paragraph must not name a class either: naming one there mislabelled an
# all-agent set as STALE-CR-DISMISSAL. Precondition and naming live in exactly one place each.
grep -Fq 'class-NEUTRAL — it never names a class' "${surveyor}" ||
  fail "the shared-precondition paragraph names a dismissal class, so an all-agent set can be mislabelled"
# The prefix is public and reproducible (CodeRabbit emits it verbatim). It is only safe because the
# failure direction is one-way; a future reuse without that asymmetry would be an authentication hole.
grep -Fq 'CONVENTION, not authentication' "${surveyor}" ||
  fail "surveyor presents the public disclosure prefix as if it authenticated authorship"
grep -Fq 'public convention, not authentication' "${constitution}" ||
  fail "constitution presents the public disclosure prefix as if it authenticated authorship"
grep -Fq 'a first line that is itself **nested' "${surveyor}" ||
  fail "surveyor counts a quote-nested disclosure as an agent marker"
# Both guards, not one: "EVERY review is agent-authored" is what stops a newer agent review's
# classification from hiding an OLDER human block — the CodeRabbit rule carries the same guard.
grep -Fq 'still dismissable: **every** CHANGES_REQUESTED on the PR is **non-human**' "${surveyor}" ||
  fail "surveyor STALE-AGENT-DISMISSAL can fire while a human block is also open"
grep -Fq 'A single human-authored block anywhere on the PR defeats both classes outright' "${surveyor}" ||
  fail "surveyor does not let a human block defeat the stale-agent class"
# A bot reviewer is neither a sibling instance nor the maintainer, so forcing it into either
# qualifier leaves a CodeRabbit CHANGES_REQUESTED with no valid token and unstates the CR rule.
# shellcheck disable=SC2016
grep -Fq 'qualifier applies to `devantler` reviews ONLY' "${surveyor}" ||
  fail "surveyor forces the agent/human qualifier onto bot reviewers"
# A classifier with no schema slot is never reportable, so pin BOTH grammar rows independently.
trusted_bot_digest_row() {
  awk -v marker="(trusted bot, $1)" '
    found && /^  / { sub(/^ +/, " "); printf "%s", $0; next }
    found { exit }
    /^- / && index($0, marker) { found = 1; printf "%s", $0 }
  ' "${surveyor}"
}
draft_row="$(trusted_bot_digest_row draft)"
promoted_row="$(trusted_bot_digest_row non-draft)"
grep -Fq 'CHANGES_REQUESTED:<author>@<sha>|CHANGES_REQUESTED:agent(devantler)@<sha>|CHANGES_REQUESTED:human(devantler)@<sha>|none>, mergeState=<…> → REVIEW-READY' <<<"${draft_row}" ||
  fail "surveyor draft digest grammar lacks the bot form or the devantler qualifiers"
grep -Fq 'CHANGES_REQUESTED:<author>@<sha>|CHANGES_REQUESTED:agent(devantler)@<sha>|CHANGES_REQUESTED:human(devantler)@<sha>|none>, mergeState=<…> → MERGE-READY' <<<"${promoted_row}" ||
  fail "surveyor non-draft digest grammar lacks the bot form or the devantler qualifiers"
grep -Fq 'STALE-AGENT-DISMISSAL | STALE-CR-DISMISSAL' <<<"${promoted_row}" ||
  fail "surveyor non-draft digest grammar cannot emit STALE-AGENT-DISMISSAL"
grep -Fq 'STALE-CR-DISMISSAL | STALE-AGENT-DISMISSAL' <<<"${draft_row}" ||
  fail "surveyor draft digest grammar cannot emit STALE-AGENT-DISMISSAL"

# The constitution carries the same defect: it declared the stale-dismissal class CodeRabbit-only
# and named `devantler` as the example of a human reviewer.
# shellcheck disable=SC2016
grep -Fq 'authorship by login alone cannot tell his block apart' "${constitution}" ||
  fail "constitution still separates maintainer from agent reviews by login alone"
grep -Fq 'when it **opens with** a leading 🤖 first-person automation' "${constitution}" ||
  fail "constitution omits the sender-marker fallback for CHANGES_REQUESTED authorship"
grep -Fq '**Ambiguity resolves to the maintainer**' "${constitution}" ||
  fail "constitution does not fail closed on ambiguous CHANGES_REQUESTED authorship"
grep -Fq 'and none sits at the current head' "${constitution}" ||
  fail "constitution lets an agent-authored review be dismissed without the staleness test"
grep -Fq 'head is ordinary feedback to fix or refute' "${constitution}" ||
  fail "constitution does not route a current-head agent finding to fix-or-refute"
# shellcheck disable=SC2016
grep -Fq 'case `STALE-AGENT-DISMISSAL`, so a run acts on the digest' "${constitution}" ||
  fail "constitution does not define the STALE-AGENT-DISMISSAL digest class"
if grep -Fq 'The class is **CodeRabbit-only**' "${constitution}"; then
  fail "constitution still declares the stale-dismissal class CodeRabbit-only"
fi

# ── gh --json field vocabularies are per-subcommand and DISJOINT (#2498) ──────
# `gh pr view` exposes 47 --json fields, `gh search prs` only 19, and neither
# accepts a GraphQL-only name. A prescribed field list that crosses that
# boundary fails at runtime with `Unknown JSON field`, which is exactly what the
# overlay used to do at three sites — 52 such errors in the 2026-07-20 → 07-27
# session corpus, the largest non-Edit tool-error signature in the window.
#
# The check is STRUCTURAL rather than a literal grep so it also catches a field
# list that is reworded or moved. The file is FLATTENED first: one of the three
# original defect sites spanned three source lines, so a line-based scan is
# blind to precisely the case that motivated this guard.
#
# The forbidden sets below are the measured cross-surface names, not the full
# vocabularies — a full mirror of `gh`'s field lists would go stale on the next
# CLI release and start failing on correct text.
pr_view_forbidden='reviewThreads merged baseRepository authorAssociation commentsCount isPullRequest isLocked repository isInMergeQueue'
search_forbidden='reviewThreads merged baseRepository mergedAt headRefName headRefOid headRepository mergeStateStatus reviewDecision statusCheckRollup files commits reviews latestReviews mergeable mergeCommit'

surveyor_flat="$(tr '\n' ' ' <"${surveyor}" | tr -s ' ')"

# Emit `<surface>\t<field-list>` for every prescribed command. The gap between
# the subcommand and its --json list must not contain another `gh `, so a list
# is never attributed to a subcommand it does not belong to.
json_specs="$(printf '%s' "${surveyor_flat}" | perl -ne '
  while (/gh (pr view|search prs|search issues|issue view)((?:(?!gh ).)*?)--json ([A-Za-z,]+)/g) {
    print "$1\t$3\n";
  }')"

[ -n "${json_specs}" ] ||
  fail "surveyor overlay: found no 'gh ... --json' commands to validate — the extractor broke"

while IFS="$(printf '\t')" read -r surface fields; do
  [ -n "${surface}" ] || continue
  case "${surface}" in
  'pr view' | 'issue view') forbidden="${pr_view_forbidden}" ;;
  'search prs' | 'search issues') forbidden="${search_forbidden}" ;;
  *) continue ;;
  esac
  for bad in ${forbidden}; do
    case ",${fields}," in
    *",${bad},"*)
      fail "surveyor overlay prescribes 'gh ${surface} --json ${fields}', but '${bad}' is not a valid ${surface} field — it fails at runtime with 'Unknown JSON field' (#2498)"
      ;;
    esac
  done
done <<EOF
${json_specs}
EOF

# ── GitHub issue dependencies stay inside the portfolio boundary (#3189) ────
#
# `issueDependenciesSummary` returns open and total counts without enumerating
# cross-repository blocker nodes. The old `gh issue view --json blockedBy`
# surface both failed on connection shape and could cross the declared scope.
grep -Fq 'issueDependenciesSummary{blockedBy totalBlockedBy}' "${surveyor}" ||
  fail "surveyor dependency reads do not use the boundary-safe blocker summary (#3189)"
if grep -Fq -- '--json issueType,blockedBy,assignees' "${surveyor}"; then
  fail "surveyor dependency reads still enumerate blocker nodes through gh issue view (#3189)"
fi

# ── Sub-issue counts are delivery evidence, never a skip reason (#2994) ────
#
# A parent whose children all closed looks identical to an untouched issue unless the survey
# reports the counts; the same query carries them. Negative control: #2994 itself, at 1/1 once
# its only child shipped, must come back with the counts rather than be rejected or hidden.
grep -Fq 'issueDependenciesSummary{blockedBy totalBlockedBy} subIssuesSummary{total completed}' "${surveyor}" ||
  fail "surveyor dependency read must also request the sub-issue summary (#2994)"
# shellcheck disable=SC2016 # Backticks are literal Markdown contract text.
grep -Fq '`subIssuesSummary` is **delivery evidence, never a skip reason**' "${surveyor}" ||
  fail "surveyor must state the sub-issue summary is delivery evidence, never a skip reason (#2994)"
grep -Fq 'Never drop, down-rank or close that candidate yourself.' "${surveyor}" ||
  fail "surveyor must forbid acting on DELIVERY-CHECK itself (#2994)"
# Only a deepened candidate has counts (agent-plugins#264): asking for them on every ranked row
# would make a surveyor invent one or run the query only to fill the field.
grep -Fq 'on every Advance candidate this query deepens.' "${surveyor}" ||
  fail "surveyor must scope sub-issue counts to the candidates its dependency query deepens (agent-plugins#264)"
grep -Fq 'you never deepen has no counts: leave the field off its row' "${surveyor}" ||
  fail "surveyor must leave the sub-issue field off a candidate it never deepens (agent-plugins#264)"
if grep -Fq 'on every Advance candidate you rank' "${surveyor}"; then
  fail "surveyor still asks for sub-issue counts on every ranked candidate (agent-plugins#264)"
fi
grep -Fq '— subissues=<completed>/<total> DELIVERY-CHECK' "${surveyor}" ||
  fail "surveyor digest must define the DELIVERY-CHECK row (#2994)"
subissue_jq="$(awk -v quote="'" '
  index($0, "subIssuesSummary{total completed} labels(first:100){totalCount nodes{name}}") { query_line = NR }
  query_line && !selected {
    if (NR > query_line + 1) exit 1
    if (!match($0, "(^|[[:space:]])--jq " quote)) {
      if (NR == query_line) next
      exit 1
    }
    $0 = substr($0, RSTART + RLENGTH)
    selected = 1
  }
  selected && substr($0, length($0), 1) == quote {
    print substr($0, 1, length($0) - 1)
    closed = 1
    exit
  }
  selected { print }
  END { if (!closed) exit 1 }
' "${surveyor}")" || fail "could not extract the dependency/sub-issue jq filter (#2994)"
[ -n "${subissue_jq}" ] || fail "could not extract the dependency/sub-issue jq filter (#2994)"
subissue_out="$(jq -c "${subissue_jq}" <<<'{"data":{"repository":{"issue":{"number":2994,"issueDependenciesSummary":{"blockedBy":0,"totalBlockedBy":0},"subIssuesSummary":{"total":1,"completed":1},"labels":{"totalCount":0,"nodes":[]}}}}}')" ||
  fail "the delivered-parent negative control was rejected (#2994)"
[ "${subissue_out}" = '{"number":2994,"openBlockedBy":0,"totalBlockedBy":0,"completedSubIssues":1,"totalSubIssues":1,"labels":[]}' ] ||
  fail "the delivered-parent negative control projected ${subissue_out} (#2994)"
if jq -c "${subissue_jq}" <<<'{"data":{"repository":{"issue":{"number":2994,"issueDependenciesSummary":{"blockedBy":0,"totalBlockedBy":0},"subIssuesSummary":{"total":1,"completed":2},"labels":{"totalCount":0,"nodes":[]}}}}}' >/dev/null 2>&1; then
  fail "a sub-issue summary with completed > total must be QUERY-UNKNOWN (#2994)"
fi

# ── The `blocked` state comes from the candidate's own label read (#3435) ────
#
# A digest named a parked issue "not blocked" from a search row that had lost its label. The
# deepening read now carries the labels, and an unread list is never an empty one.
grep -Fq 'subIssuesSummary{total completed} labels(first:100){totalCount nodes{name}}' "${surveyor}" ||
  fail "surveyor dependency read must also request the candidate's labels (#3435)"
# shellcheck disable=SC2016 # Backticks are literal Markdown contract text.
grep -Fq '`labels` is **the only source for the `blocked` state**' "${surveyor}" ||
  fail "surveyor must judge the blocked state from the candidate's own label read (#3435)"
grep -Fq 'Never write "not blocked" without this read' "${surveyor}" ||
  fail "surveyor must not report an unread candidate as not blocked (#3435)"
grep -Fq -- '— labels=<name,...>|none' "${surveyor}" ||
  fail "surveyor digest must define the labels field (#3435)"
_label_fixture() {
  jq -c --argjson labels "$1" '.data.repository.issue.labels=$labels' \
    <<<'{"data":{"repository":{"issue":{"number":3101,"issueDependenciesSummary":{"blockedBy":0,"totalBlockedBy":0},"subIssuesSummary":{"total":0,"completed":0}}}}}'
}
label_out="$(jq -c "${subissue_jq}" <<<"$(_label_fixture '{"totalCount":1,"nodes":[{"name":"blocked"}]}')")" ||
  fail "a complete label list was rejected (#3435)"
[ "${label_out}" = '{"number":3101,"openBlockedBy":0,"totalBlockedBy":0,"completedSubIssues":0,"totalSubIssues":0,"labels":["blocked"]}' ] ||
  fail "the parked-issue control projected ${label_out} (#3435)"
for _bad_labels in 'null' '{"totalCount":2,"nodes":[{"name":"roadmap"}]}' '{"nodes":[]}' '{"totalCount":0}' '{"totalCount":1,"nodes":[{}]}' '{"totalCount":1,"nodes":[null]}'; do
  if jq -c "${subissue_jq}" <<<"$(_label_fixture "${_bad_labels}")" >/dev/null 2>&1; then
    fail "a label list of ${_bad_labels} must be QUERY-UNKNOWN, never unblocked (#3435)"
  fi
done
if jq -c "${subissue_jq}" <<<'{"data":{"repository":{"issue":{"number":3101,"issueDependenciesSummary":{"blockedBy":0,"totalBlockedBy":0},"subIssuesSummary":{"total":0,"completed":0}}}}}' >/dev/null 2>&1; then
  fail "an absent label list must be QUERY-UNKNOWN, never unblocked (#3435)"
fi

# --- GitHub-managed code scanning is not repository breakage (#2536) ----------
#
# A default-setup code-scanning run has no workflow file to fix and GitHub refuses to re-run it, so
# ranking it at rung 0 — which preempts everything — burns a run's opening minutes on something
# structurally unactionable that self-heals. It must still be REPORTED, because a failure persisting
# across several scheduled ticks is a real signal.

grep -Fq 'dynamic/github-code-scanning/' "${surveyor}" ||
  fail "surveyor must classify runs whose path starts 'dynamic/github-code-scanning/' as GitHub-managed (#2536)"

grep -Fq 'GITHUB-MANAGED-SCAN (NO-ACTION) <repo> <workflow> @<sha> failed' "${surveyor}" ||
  fail "surveyor must define the GITHUB-MANAGED-SCAN (NO-ACTION) digest line (#2536)"

grep -Fq 'a GITHUB-MANAGED (NO-ACTION) line never makes this false' "${surveyor}" ||
  fail "surveyor must state that a one-off GitHub-managed run never sets nothing_on_fire: false (#2536)"

# --- The carve-out is a PROPERTY test, not a path allow-list (#2704) ----------
#
# Keying the class on one enumerated path failed OPEN for every other managed path: measured
# 2026-08-07, all 21 red runs on ksail's main were `dynamic/dependabot/`, which the single-path form
# did not cover, so a run applying rung 0 literally would have declared a fire with no workflow file
# to repair and no way to re-run it.

grep -Fq 'dynamic/dependabot/' "${surveyor}" ||
  fail "surveyor must cover Dependabot's managed update runs, not only code scanning (#2704)"

grep -Fq 'GITHUB-MANAGED (NO-ACTION) <repo> <workflow> @<sha> failed' "${surveyor}" ||
  fail "surveyor must define the general GITHUB-MANAGED (NO-ACTION) digest line (#2704)"

grep -Fq 'GITHUB-MANAGED (REPEATED — ACTIONABLE)' "${surveyor}" ||
  fail "surveyor must define the general GITHUB-MANAGED (REPEATED — ACTIONABLE) digest line (#2704)"

# The property must require BOTH conditions. `event: dynamic` alone is not the test — the property
# that makes a run unfixable here is that no workflow file exists in the repository, and the
# surveyor must say so rather than matching a bare event.
grep -Fq 'no workflow file exists in the repository' "${surveyor}" ||
  fail "surveyor must define the managed class by 'no workflow file exists in the repository', not a bare event match (#2704)"

# The streak escalation is the SAFETY NET that makes broadening the class safe. If a future edit
# broadened the exemption without it, an actionable managed failure could hide indefinitely — so the
# surveyor must state the coupling explicitly, not merely happen to contain both rules.
grep -Fq 'escalation is what makes the property test safe' "${surveyor}" ||
  fail "surveyor must state that the streak escalation is what bounds the broadened property test (#2704)"

# The escalation is only a real safety net if the streak is counted over the right unit. One managed
# workflow_id can aggregate many INDEPENDENT jobs: measured 2026-08-07, ksail's dynamic/dependabot/
# runs share one workflow_id and carry a distinct name per dependency+directory. Counting consecutive
# reds across that mixed history would escalate two unrelated FIRST failures as a streak, and let an
# unrelated green break a genuine one — so broadening the class without this makes the escalation
# report noise instead of bounding the exemption.
grep -Fq "not by \`workflow_id\` alone" "${surveyor}" ||
  fail "surveyor's streak walk must group by run name, not workflow_id alone (#2704)"

# 🔴 The RAW name is not that unit — Dependabot appends a per-run id ("… - Update #1510869626"), so
# ksail's 48 dynamic/dependabot/ runs on main carry 48 DISTINCT names. An exact-name filter returns
# one run, the streak can never reach 2, and (REPEATED — ACTIONABLE) can never fire — which would
# make the exemption permanent for every managed path instead of one run deep, destroying the safety
# net that justifies the property test. Require the id to be stripped before grouping, and pin the
# absence of the exact-match form so it cannot come back.
# The id strip, the null-name guard, the red set and the main-only filter now live in
# managed-run-streak.sh, whose own self-test proves each with an ablation. What this file pins is
# that the survey CALLS it: the WHOLE executable line, never an isolated fragment, so a superseded
# hand-count recipe quoted in prose cannot satisfy it. The call emits one object per run, so
# --paginate cannot restart a grouping at a page boundary, and carries each page's total_count, so
# the helper can refuse a read that died mid-pagination (#2704, #2939, #3586).
grep -Fq "\`gh api --paginate \"repos/devantler-tech/<repo>/actions/workflows/<workflow_id>/runs?branch=main&per_page=100\" --jq '.total_count as \$total | .workflow_runs[] | {id, name, status, conclusion, created_at, head_branch, total_count: \$total, judged: (.id == <red-run-id>)}' | <repo-root>/.claude/scripts/managed-run-streak.sh --input -\`" "${surveyor}" ||
  fail "surveyor's streak walk must call managed-run-streak.sh with one object per run and its page total_count (#2704, #2939, #3586)"

grep -Fq "| [((.name // \"\") | sub(" "${surveyor}" &&
  fail "surveyor must not prescribe the hand-counted TSV streak walk the helper replaced (#3586)"

grep -Fq "select(.name == \$ENV.RUN_NAME)" "${surveyor}" &&
  fail "surveyor must not match the RAW run name — the per-run id caps every streak at 1 (#2704)"

# A run name is untrusted: a workflow's run-name: can be built from a pull-request title, so a name
# carrying a quote would terminate an interpolated jq string and the rest would parse as filter
# syntax. Pin the absence of the interpolated form.
grep -Fq 'select(.name == "<name>")' "${surveyor}" &&
  fail "surveyor must not interpolate an untrusted run name into the --jq filter (#2704)"

# The environment handoff is not a safe alternative: the read-only guard refuses a $ENV read inside
# --jq and an assignment prefix in front of gh, both correctly, so that recipe failed closed in ~54
# surveyor dispatches (2026-08-25 → 09-16). The query takes no parameter and the surveyor matches by
# reading its output (#2939). Pin both refused shapes absent, and the page-restarting array wrapper.
grep -Fq "\$ENV.RUN_NAME" "${surveyor}" &&
  fail "surveyor must not read the run name from \$ENV — the forge guard refuses it (#2939)"

grep -Fq "RUN_NAME=\"\$run_name\" gh api" "${surveyor}" &&
  fail "surveyor must not prefix gh with a run-name assignment — the forge guard refuses it (#2939)"

grep -Fq -e "--jq '[.workflow_runs[]" "${surveyor}" &&
  fail "surveyor's paginated streak walk must not wrap runs in an array — --jq runs per page (#2939)"

# AGENTS.md must carry the same property test, or the two surfaces disagree about what preempts a run.
grep -Fq 'dynamic/dependabot/' "${constitution}" ||
  fail "AGENTS.md rung-0 must cover Dependabot's managed runs, not only code scanning (#2704)"

grep -Fq 'never by an enumerated path' "${constitution}" ||
  fail "AGENTS.md rung-0 must state the managed carve-out as a property test, not a path list (#2704)"

# Both halves of the property, not just the paths it currently covers: an edit that dropped either
# condition would leave the greps above green while the carve-out silently stopped being a property.
grep -Fq 'event: dynamic' "${constitution}" ||
  fail "AGENTS.md must require the dynamic event for managed runs (#2704)"

grep -Fq "path\` under \`dynamic/\`" "${constitution}" ||
  fail "AGENTS.md must require a dynamic/ path for managed runs (#2704)"

# RED SET — the streak predicate must match telemetry's, which counts startup_failure as red. A
# managed run whose config will not parse concludes startup_failure on every attempt, so omitting it
# means such a run can never accumulate a streak and reports NO-ACTION forever with coverage dead.
grep -Fq "failure\`, \`timed_out\` OR \`startup_failure\`" "${surveyor}" ||
  fail "surveyor's managed streak must treat startup_failure as red, as telemetry does (#2704)"

grep -Fq 'failure OR timed_out OR startup_failure' "${surveyor}" ||
  fail "surveyor's REPEATED escalation must treat startup_failure as red (#2704)"

grep -Fq "timed_out\` or \`startup_failure\`) on the next run of \`main\`" "${constitution}" ||
  fail "AGENTS.md rung-0 must treat startup_failure as red for managed runs (#2704)"

# ESCALATION — the exemption covers only the FIRST failure of a streak. A scan still failing on the
# next scheduled run is ours to repair (build, code-scanning config, or advanced setup), and must not
# sit behind a permanent NO-ACTION line while security coverage is silently dead.
grep -Fq 'GITHUB-MANAGED-SCAN (REPEATED — ACTIONABLE)' "${surveyor}" ||
  fail "surveyor must escalate a GitHub-managed scan that fails on consecutive scheduled runs (#2536)"

grep -Fq 'Only the **first** failure of a streak is exempt' "${surveyor}" ||
  fail "surveyor must bound the GitHub-managed exemption to the first failure of a streak (#2536)"

grep -Fq 'but a (REPEATED — ACTIONABLE) one does' "${surveyor}" ||
  fail "surveyor must count a repeated GitHub-managed failure against nothing_on_fire (#2536)"

# NEGATIVE CONTROL — the repository's own failing workflow must remain rung-0 breakage. Without this,
# a future edit could exempt runs wholesale and every assertion above would still pass.
#
# Two assertions, because the digest LINE and the CLASSIFICATION are separable: an edit could keep the
# `CI red on main` template while quietly detaching it from `nothing_on_fire`, and the line's presence
# alone would not notice.
grep -Fq '<repo>: CI red on main @<sha>' "${surveyor}" ||
  fail "surveyor must still report a repository-owned failing workflow as CI red on main (#2536)"

grep -Fq 'true only if NO CI red on main' "${surveyor}" ||
  fail "surveyor must keep a repository-owned red on main driving nothing_on_fire: false — the GitHub-managed exemption must not detach the general rule (#2536)"

# The rung-0 definition in the constitution must carry the same carve-out, or the two surfaces
# disagree about what preempts a run.
grep -Fq 'A failing GitHub-*managed* run is NOT breakage' "${constitution}" ||
  fail "AGENTS.md rung-0 must state that a GitHub-managed run is not breakage (#2536)"

# The constitution must carry the STREAK BOUND too. Without this, AGENTS.md could be edited to exempt
# every repeated failure while the overlay still escalates — the two surfaces would then disagree about
# whether dead security scanning is breakage, and only the overlay assertion above would notice.
grep -Fq 'Only the first failure of a streak' "${constitution}" ||
  fail "AGENTS.md must bound the GitHub-managed exemption to the first failure of a streak (#2536)"

# The streak walk must use the same red set and the same branch filter as the red-set query, or it
# misclassifies timeout streaks and lets pull-request scans pollute the history.
grep -Fq "Red means \`failure\`, \`timed_out\` OR \`startup_failure\`" "${surveyor}" ||
  fail "surveyor's streak walk must treat timed_out as red, matching the red set (#2536)"

grep -Fq 'runs?branch=main&per_page=100' "${surveyor}" ||
  fail "surveyor's streak walk must filter to main, or a PR-triggered managed run pollutes it (#2536)"

# The exemption must never rest on `event: dynamic` ALONE — `dynamic` stays a legitimate main-branch
# event, so a bare event match would exempt any future managed run type wholesale. #2704 broadened the
# class from one hard-coded path to a property, and this guard is what keeps that property honest: it
# requires BOTH the dynamic event and a `dynamic/` path, i.e. "no workflow file exists in the
# repository". The original #2536 wording ('never on `event: dynamic` alone') stated the same
# constraint; the assertion now pins the constraint itself rather than that one phrasing, so a
# rewording cannot drop the protection and a bare-event match still fails.
grep -Fq 'it is not a bare event match' "${surveyor}" ||
  fail "surveyor must not key the GitHub-managed exemption on 'event: dynamic' alone (#2536, #2704)"

grep -Fq "Requiring **both** \`event: dynamic\` and a \`dynamic/\` path" "${surveyor}" ||
  fail "surveyor must require BOTH the dynamic event and a dynamic/ path for the managed carve-out (#2536, #2704)"

# --- Ownership disclosure is a literal test with its own UNKNOWN, not a prefix boolean (#2762) ----------
# Measured 2026-08-11 (snapshot n=75; the corpus is live and drifts, so this documents the ORIGINAL
# defect rather than a current total): the two-valued
# `disclosure=<yes|no>` field was 100% precise when it said `yes` (26/26 routine) but carried NO
# information when it said `no` — 49 of 75 rows (65%), collapsing three classes that demand OPPOSITE
# actions: 5 maintainer-interactive (HANDS-OFF), 7 routine whose disclosure simply is not at position
# zero, and 37 with no marker at all. Acting on that conflation mutated two of the maintainer's
# interactive PRs (platform#2985, #3034) via `gh pr update-branch`.
# The grammar must sit on the digest row that carries the field, so read that row alone.
# grep exits 1 for no match and 2 for a failed read: only the first is a missing rule. A failed
# read is UNKNOWN, so it leaves with status 2 and never as a finding.
_disclosure_unknown() {
  echo "portfolio surveyor contract: UNKNOWN — $*" >&2
  exit 2
}
[ -r "${surveyor}" ] || _disclosure_unknown "surveyor file is not readable, so its disclosure rules are unchecked (#3513)"
_disclosure_row=$(grep -F -- "— \`devantler\`, draft=<true|false>" "${surveyor}") || [ "$?" -eq 1 ] ||
  _disclosure_unknown "surveyor could not be read for its devantler digest row (#3513)"
[ -n "${_disclosure_row}" ] ||
  fail "surveyor digest row for a devantler pull request was not found, so its disclosure grammar is unchecked (#3513)"
grep -Fq 'disclosure=<routine|interactive|none|unknown>' <<<"${_disclosure_row}" ||
  fail "surveyor must emit the ownership disclosure field with its unknown value, not a yes/no boolean (#2762, #3513)"
# #3513 — since #3110 the classifier exits 2 on an empty or unreadable body. The digest needs a value
# for that outcome, or the only one left to report is `none`, the all-clear #3110 removed. Each rule
# is checked where it is used: the value list, and the line directly above the classifier call.
_disclosure_values=$(sed -n '/^     four values:$/,/^     ```sh$/p' "${surveyor}") ||
  _disclosure_unknown "surveyor could not be read for its disclosure value list (#3513)"
grep -Fq '```sh' <<<"${_disclosure_values}" ||
  fail "surveyor disclosure value list was not found, so its unknown value is unchecked (#3513)"
grep -Fq "the classifier exited \`2\`: the body was empty, whitespace-only or unreadable" <<<"${_disclosure_values}" ||
  fail "surveyor must define disclosure=unknown as the classifier exit-2 outcome (#3513)"
grep -Fq "**Never \`none\`** — nothing was read, so nothing was found absent." <<<"${_disclosure_values}" ||
  fail "surveyor must forbid folding an unread body into disclosure=none (#3513)"
_disclosure_call=$(grep -B1 'pr-ownership-disclosure\.sh --input -$' "${surveyor}") || [ "$?" -eq 1 ] ||
  _disclosure_unknown "surveyor could not be read for its classifier invocation (#3513)"
[ -n "${_disclosure_call}" ] ||
  fail "surveyor classifier invocation was not found, so its exit-2 comment is unchecked (#3513)"
grep -Fq "# Prints interactive, routine or none. Exit 2 prints no verdict: report disclosure=unknown." <<<"${_disclosure_call}" ||
  fail "surveyor invocation must name the exit-2 outcome and the value it reports (#3513)"
! grep -Fq "disclosure=<routine|interactive|none>" "${surveyor}" ||
  fail "surveyor still carries the three-valued grammar that has no value for an unread body (#3513)"

# Position is a red herring and must never be reinstated as the discriminator: platform#2985 carries
# the maintainer literal at the START of the body and #3034 carries it as a trailing line, so an
# anchored check misses one of them whichever end it anchors to.
grep -Fq 'which literal, never where it sits' "${surveyor}" ||
  fail "surveyor must discriminate ownership by WHICH literal, not by its position (#2762)"

# The interactive literal must be searched over the WHOLE body.
grep -Fq 'Generated with [Claude Code]' "${surveyor}" ||
  fail "surveyor must name the maintainer-interactive literal it matches on (#2762)"

# Fail-safe precedence: the contract's own asymmetry — reading the maintainer's PR as the routine's
# licenses an unrequested mutation, while the reverse merely parks a PR a later run can pick up.
grep -Fq 'interactive wins' "${surveyor}" ||
  fail "surveyor must resolve a both-literals body to interactive, the fail-safe direction (#2762)"

# The constitution must name the literal rather than a position-based 'trailer', which is what made
# the prefix-only reading look correct.
grep -Fq 'Generated with [Claude Code]' "${constitution}" ||
  fail "AGENTS.md must name the maintainer-interactive literal (#2762)"

grep -Fq 'position is not the discriminator' "${constitution}" ||
  fail "AGENTS.md must state that the ownership discriminator is the literal, not its position (#2762)"

# The harness injects that same literal as a PR-body attribution footer into EVERY Claude session,
# scheduled ones included, so a routine PR that follows it classifies `interactive` and the
# maintainer's steer on the routine's own PR is read as commentary. Measured 2026-09-15: 47 of 79
# `claude/*` PRs since 2026-09-07 carried both markers, 0 of 29 `codex/*`. The fix is at the
# SOURCE (a scheduled run omits the footer; the reminder defers to CLAUDE.md), never a precedence
# flip that would read an interactive PR carrying both markers as the routine's (#3157).
grep -Fq 'A scheduled run never emits this literal' "${constitution}" ||
  fail "AGENTS.md must forbid scheduled runs from emitting the interactive literal (#3157)"
grep -Fq 'the reminder defers to the user' "${constitution}" ||
  fail "AGENTS.md must record that the harness footer reminder yields to this contract (#3157)"
grep -Fq 'never by letting the routine disclosure outrank it' "${constitution}" ||
  fail "AGENTS.md must reject resolving #3157 by flipping marker precedence (#3157)"

# The two literals are NOT symmetric, and collapsing them is the P1 Codex caught on #2767: only the
# interactive literal is decisive. `Generated by the` also appears on maintainer-interactive PRs, so
# it corroborates the orchestrator's creation record rather than replacing it — the surveyor keeps
# every such PR OWNERSHIP-UNVERIFIED and a `routine` value is never authority to write.
grep -Fq "is decisive, \`routine\` is only corroborating" "${surveyor}" ||
  fail "surveyor must mark the routine literal corroborating, not decisive (#2762)"

grep -Fq 'NEVER does' "${constitution}" ||
  fail "AGENTS.md must deny the routine literal standalone ownership authority (#2762)"

# The literals carry no markdown emphasis. A bolded quotation of them in prose is what trains the
# next implementer to grep a string that matches nothing (the same trap recorded at t1058).
grep -Fq 'never grep a bolded form' "${constitution}" ||
  fail "AGENTS.md must warn that the ownership literals carry no markdown emphasis (#2762)"

grep -Fq 'never grep a bolded form' "${surveyor}" ||
  fail "surveyor must warn that the interactive literal carries no markdown emphasis (#2762)"

grep -Fq 'Generated **with** [Claude Code]' "${surveyor}" &&
  fail "surveyor must not quote the interactive literal in a bolded form that matches no real body (#2762)"

# Both literals use IDENTICAL matching syntax (a structural line, with fenced content NOT suppressed
# -- see the no-fence-state decision below); only the ownership
# WEIGHT differs -- interactive decides alone, routine only corroborates. An earlier revision of this
# PR matched them with different strictness; that framing was an artifact of fixing one literal at a
# time, and leaving it in the definition let an implementation legitimately match interactive loosely
# and recreate the permanent false HANDS-OFF (Codex P2). Both halves are pinned so neither drifts.
grep -Fq 'begins with the marker' "${surveyor}" ||
  fail "surveyor must line-anchor the routine literal, not match it anywhere (#2762)"

grep -Fq 'begins with the marker' "${constitution}" ||
  fail "AGENTS.md must line-anchor the routine literal (#2762)"

# NOT `grep -Fq 'anywhere'` — that word occurs in unrelated surveyor prose, so the assertion passed
# regardless of the rule and would have stayed green if the match were swapped for a body-start
# anchor (Codex P2 on #2767). Worse, ablating EVERY occurrence made it look like it fired. Pin a
# phrase that exists nowhere else and states the rule itself.
grep -Fq 'Both literals are matched as a STRUCTURAL LINE, anywhere in the body' "${surveyor}" ||
  fail "surveyor must match both literals as a structural line anywhere in the body (#2762)"

grep -Fq 'Never a bare substring, and never anchored to the body start' "${surveyor}" ||
  fail "surveyor must forbid BOTH a bare substring and a body-start anchor (#2762)"

grep -Fq 'structural line' "${constitution}" ||
  fail "AGENTS.md must require structural-line matching for the ownership literals (#2762)"

# The malformed-placement tolerance must not read as an emission convention (Codex P2 on #2767).
grep -Fq 'DEFECTS, not the convention' "${constitution}" ||
  fail "AGENTS.md must mark a below-heading disclosure a defect, not the convention (#2762)"

# `none` is a real third state with its own contract: it means neither literal was found, and it is
# a synonym for NEITHER party. Asserting only that the enum lists three spellings would pass on a
# definition that never says what `none` means (CodeRabbit 🟡 Minor on #2767).
grep -Fq 'neither literal' "${surveyor}" ||
  fail "surveyor must define \`none\` as neither literal present (#2762)"

grep -Fq 'not** a synonym for the maintainer' "${surveyor}" ||
  fail "surveyor must state that \`none\` is not a synonym for the maintainer's PR (#2762)"

grep -Fq 'resolves it from its creation record' "${surveyor}" ||
  fail "surveyor must route the \`none\` case to the orchestrator's creation record (#2762)"

# NO fenced-block suppression. Six review rounds each found one more container spelling past a fence
# detector, and a 1029-body portfolio differential (2026-08-11) showed the whole state machine changes
# ZERO verdicts. Both sites must state that absence explicitly, because a reader who finds no fence
# rule cannot otherwise tell a deliberate omission from an oversight — and re-adding one silently is
# exactly how the enumeration loop restarts.
for _site in "${surveyor}" "${constitution}"; do
  _n="$(basename "${_site}")"
  grep -Fq 'there is NO fenced-block suppression' "${_site}" ||
    fail "${_n} must state that fenced blocks are NOT suppressed when matching a marker (#2762)"
  # The absence is only defensible with its measurement and its named cost. Without the cost clause a
  # later round reads the omission as a bug and "fixes" it; without the measurement the omission has
  # no evidence behind it.
  grep -Fq '1029 portfolio PR bodies' "${_site}" ||
    fail "${_n} must carry the corpus size behind the no-fence decision (#2762)"
  # The cost is now an ATTRIBUTION cost, not a parked PR: the driving half of HANDS-OFF was retired
  # on 2026-08-08, so a fenced example misreads whose control channel a `devantler` comment is rather
  # than freezing the PR. What must still be stated is that the cost is named and measured.
  grep -Fq 'fences an example' "${_site}" ||
    fail "${_n} must name the accepted cost of dropping fence suppression (#2762)"
  grep -Fq 'measured incidence is **0**' "${_site}" ||
    fail "${_n} must state the measured incidence of that accepted cost (#2762)"
done

# The two rules that REMAIN serve the matcher, not example-suppression. The org PR template puts the
# disclosure under a `- ` bullet, so losing the container prefix loses real disclosures.
#
# The CONSTITUTION states them as prose, because a reader deciding whether a PR is the maintainer's
# needs the rule in front of them. The SURVEYOR does not restate them — it calls the classifier, whose
# Go tests pin the same two rules executably. Carrying the matcher as prose in both places is what
# produced the defect this split fixes: on 2026-08-11 a run reported `disclosure=none` for four live
# maintainer PRs whose interactive literal sat on the LAST line of the body, while the prose above it
# already forbade position anchoring and already named platform#3034 as the worked example (#2784).
grep -Fq 'container prefix' "${constitution}" ||
  fail "AGENTS.md must read a marker line through its Markdown container prefix (#2762)"
grep -Fq 'four or more spaces of indentation at the current depth' "${constitution}" ||
  fail "AGENTS.md must exclude Markdown indented code blocks from marker matching (#2762)"

# The surveyor must DELEGATE rather than re-derive. Without this the prose could quietly grow a second
# matcher back and drift from the classifier again.
# Match the COMPLETE invocation, not just the filename: a bare filename check still passes if the
# command form or its required --repo/--pr arguments are dropped, leaving an instruction that names
# the classifier without saying how to run it.
grep -Fq '.claude/scripts/pr-ownership-disclosure.sh --repo <owner>/<repo> --pr <n>' "${surveyor}" ||
  fail "portfolio-surveyor.md must carry the full ownership-classifier invocation (#2784)"
# The PRESCRIBED form must start at the forge. The read-only guard rejects a local producer such as
# `printf` in leading position even when the classifier path itself is exact, so a filename-only
# assertion can keep the production call dead while this test stays green.
grep -Fq 'gh pr view <n> --repo devantler-tech/<repo> --json body --jq .body | <repo-root>/.claude/scripts/pr-ownership-disclosure.sh --input -' "${surveyor}" ||
  fail "portfolio-surveyor.md must prescribe the forge-first ownership-classifier invocation"

# #3127 — the template above pins the SHAPE and says nothing about what `<repo-root>` must RESOLVE
# to, so the substitution rule could be (and was) ambiguous with this suite fully green. The guard
# admits the classifier only when the invoked word is byte-identical to the forge hook's declaration
# `${REPO_ROOT}/.claude/scripts/pr-ownership-disclosure.sh`. REPO_ROOT follows "$CLAUDE_PROJECT_DIR",
# which the harness resolves to the worktree in some dispatch shapes and to the shared checkout in
# others, so since #3732 the hook also declares a byte-identical copy at the payload `cwd`'s checkout:
# only the worktree path is admitted in every shape. Measured: five denials
# of the absolute form AFTER the absolute-path fix shipped — four on 2026-08-30T20:13 and one on
# 2026-08-31T07:06:27Z — each from a session running in a worktree that typed the shared path.
# Scope every assertion below to the substitution rule ITSELF. Searching the whole document lets a
# future ambiguous instruction sit INSIDE the rule while an unrelated line elsewhere keeps the
# positive greps green, and lets any prohibited wording other than the one measured phrase survive
# untouched — the same "pins the string, not the value" defect this block exists to close, one level
# up. The block is delimited by the prescribed invocation (already pinned above) and the rule's own
# closing sentence, so it tracks the rule rather than line numbers.
_subst_rule=$(sed -n '/pr-ownership-disclosure\.sh --input -/,/Use the exact forge-first pipeline above\./p' "${surveyor}")
# An empty extraction would make the negative assertion below pass VACUOUSLY, so it is checked
# first: a checker whose input is empty proves nothing (#3127).
[ -n "${_subst_rule}" ] ||
  fail "portfolio-surveyor.md must keep the <repo-root> substitution rule as one extractable block (#3127)"
grep -Fq "\`<repo-root>\` is the checkout this survey is RUNNING IN" <<<"${_subst_rule}" ||
  fail "portfolio-surveyor.md must resolve <repo-root> to the checkout the survey RUNS IN (#3127)"
# The measured wrong answer must be recorded, not merely the right one: a rule that names only the
# correct value leaves the reading that produced the defect available to the next reader.
grep -Fq 'never the shared main checkout' <<<"${_subst_rule}" ||
  fail "portfolio-surveyor.md must record the shared main checkout as the wrong substitution (#3127)"
# And no surveyed-checkout phrasing may survive anywhere in the rule. Rejecting a FAMILY rather than
# the single measured phrase is the point: the defect WAS a wording, so the next one is a different
# wording.
grep -Eiq 'absolute path of the checkout you|checkout (you are |being )?survey(ing|ed)|repositor(y|ies) under survey' <<<"${_subst_rule}" &&
  fail "portfolio-surveyor.md must not tell the surveyor to use the checkout it is SURVEYING (#3127)"

# And the classifier must exist, be executable, and actually pin the two matcher rules — otherwise the
# delegation above points at nothing and the guarantee is lost rather than moved.
_classifier="${repo_root}/.claude/scripts/pr-ownership-disclosure.sh"
_classifier_src="${repo_root}/.claude/scripts/pr-ownership-disclosure-go/main.go"
_classifier_test="${repo_root}/.claude/scripts/pr-ownership-disclosure-go/main_test.go"
[ -x "${_classifier}" ] ||
  fail "pr-ownership-disclosure.sh must exist and be executable (#2784)"
grep -Fq 'stripContainers' "${_classifier_src}" ||
  fail "the classifier must strip Markdown container prefixes (#2784)"
grep -Fq 'codeBlockIndent' "${_classifier_src}" ||
  fail "the classifier must exclude Markdown indented code blocks (#2784)"
# The regression itself, pinned executably rather than described.
grep -Fq 'TestBodyStartAnchorWouldFail' "${_classifier_test}" ||
  fail "the classifier's tests must pin the body-start-anchor regression (#2784)"

# BEHAVIOURAL fixture, not another prose pin. The assertions above pin what the definition SAYS; this
# pins that the stated rule, implemented literally, actually classifies the shapes we depend on. Codex
# correctly noted on #2767 that the grep assertions exercise no behaviour, so a rule could be worded
# correctly and still be unimplementable or wrong on the cases that matter.
# STRIP a line's Markdown container prefix, setting OWN_CONTENT / OWN_CODE. This is what makes the
# match STRUCTURAL rather than a bare substring: the org PR template puts the disclosure under a
# `- ` bullet, so a container-blind matcher misses real disclosures.
#
# The prefix is consumed and DISCARDED, never returned. It used to be returned as OWN_PREFIX so the
# fence detector could anchor a closer to its opener's depth; with no fence state, nothing reads it,
# and keeping it would be dead code that implies a comparison the classifier no longer makes.
#
# Containers consumed: up to three spaces of alignment, blockquote `>` markers (plus one optional
# following space), and `-`/`*` list markers. A list marker counts only when whitespace follows it,
# so `**bold` keeps its asterisks and stays ordinary prose.
#
# OWN_CODE marks a Markdown INDENTED CODE BLOCK — four or more spaces of indentation at the current
# container depth. Such a line is literal text and carries no disclosure marker. Without this,
# four-space-indented example markup is read as the real thing.
ownership_split() {
  local ln="$1" n c
  OWN_CONTENT=''
  OWN_CODE=0
  while :; do
    n=0
    while :; do
      c="${ln:0:1}"
      case "${c}" in
      ' ') n=$((n + 1)) ;;
      '	') n=$((n + 4)) ;;
      *) break ;;
      esac
      ln="${ln:1}"
      [ "${n}" -ge 4 ] && {
        OWN_CODE=1
        break
      }
    done
    [ "${OWN_CODE}" -eq 1 ] && break
    case "${ln}" in
    '>'*)
      ln="${ln#>}"
      # One space OR tab is the blockquote's own separator. Consuming only the space would leave a
      # tab to be counted as four columns by the indentation cap, so a tab-separated blockquote
      # would read as an indented code block and its marker would be MISSED -- the dangerous
      # direction, since a missed interactive marker makes the maintainer's PR look like ours.
      case "${ln}" in
      ' '* | '	'*) ln="${ln:1}" ;;
      esac
      continue
      ;;
    '-'' '* | '-''	'* | '*'' '* | '*''	'*)
      # Consume the list marker AND its separator, for the same reason the
      # blockquote branch above does: leaving a TAB behind lets the next pass
      # count it as four columns, read the line as an indented code block, and
      # discard the marker. The fix was applied to `>` and not here, so
      # `-<tab>🤖 Generated with [Claude Code]` -- a list-wrapped interactive
      # disclosure -- was classified `routine`, i.e. the maintainer's PR read
      # as ours. That is the expensive direction, so both branches must agree.
      ln="${ln:1}"
      case "${ln}" in
      ' '* | '	'*) ln="${ln:1}" ;;
      esac
      continue
      ;;
    esac
    break
  done
  OWN_CONTENT="${ln}"
}

# Sets OWN_INTER/OWN_ROUTINE. There is deliberately NO fence state here: a marker line counts wherever
# it appears. Six review rounds each found one more container spelling that got past a delimiter-aware
# fence detector, and a 1029-body portfolio differential (2026-08-11) measured that the whole state
# machine changes ZERO verdicts -- so it bought an unbounded enumeration and decided nothing. The cost
# of dropping it is a PR that FENCES an example of the interactive literal parking itself HANDS-OFF:
# the cheap direction (our own PR waits for a human), measured incidence 0.
ownership_scan() {
  local body ln content inter=0 routine=0
  body="$(printf '%b' "$1")"
  while IFS= read -r ln; do
    ownership_split "${ln}"
    content="${OWN_CONTENT}"

    # An indented code block is literal text at every level, so it carries no marker.
    if [ "${OWN_CODE}" -eq 1 ]; then continue; fi

    case "${content}" in '🤖'*) content="${content#🤖}" ;; esac
    while [ -n "${content}" ]; do
      case "${content}" in ' '* | '	'*) content="${content#?}" ;; *) break ;; esac
    done
    case "${content}" in
    'Generated with [Claude Code]'*) inter=1 ;;
    'Generated by the'*) routine=1 ;;
    esac
    # Process substitution, never a pipe: a piped `while` runs in a subshell, so `inter` and
    # `routine` would be set there and discarded, and every body would classify `none`. Measured:
    # a counter incremented in a piped loop reads 0 afterwards and 2 through process substitution.
  done < <(printf '%s\n' "${body}")
  OWN_INTER="${inter}"
  OWN_ROUTINE="${routine}"
}

ownership_fixture() {
  ownership_scan "$1"
  # `interactive` wins ties: reading the maintainer's PR as ours licenses an unrequested mutation,
  # while the reverse merely parks one of ours until a human looks.
  if [ "${OWN_INTER}" -eq 1 ]; then
    printf 'interactive\n'
  elif [ "${OWN_ROUTINE}" -eq 1 ]; then
    printf 'routine\n'
  else printf 'none\n'; fi
}

expect_class() {
  got="$(ownership_fixture "$2")"
  [ "$got" = "$1" ] || fail "ownership classifier: expected $1, got $got — for: $3 (#2762)"
}

ROUTINE_LINE='> \xf0\x9f\xa4\x96 Generated by the Agentic Engineer'
INTER_LINE='> \xf0\x9f\xa4\x96 Generated with [Claude Code](https://claude.com/claude-code)'

expect_class interactive "${INTER_LINE}" 'leading marker line (#2985 shape)'
expect_class interactive "text\n\xf0\x9f\xa4\x96 Generated with [Claude Code](https://x)" 'trailing marker line (#3034 shape)'
expect_class routine "### Motivation\n\n- ${ROUTINE_LINE}" 'disclosure under the org template heading'
expect_class routine "${ROUTINE_LINE}\n\nbody" 'canonical routine disclosure'
expect_class none 'no marker at all here' 'unmarked body'
# the false-positive shape this PR closed: a bare substring match reads prose ABOUT the convention as
# a disclosure, so a PR discussing it parks itself HANDS-OFF forever. Line structure is what fixes it.
expect_class routine "${ROUTINE_LINE}\n\nwe match Generated with [Claude Code] inline" 'marker quoted mid-sentence must NOT win'

# `interactive wins` is the fail-safe for a body carrying BOTH markers. No live PR carries both, so it
# is LATENT — which is exactly why it needs a fixture: nothing else fails if it is removed. Without
# these two cases, reordering the classifier to test ROUTINE before INTER leaves every other fixture
# green while the mixed case silently becomes `routine`, i.e. "safe to drive the maintainer's PR".
# Both orders are asserted, because precedence must not depend on which marker appears first.
expect_class interactive "${ROUTINE_LINE}\n\n${INTER_LINE}" 'both markers, routine first -> interactive wins'
expect_class interactive "${INTER_LINE}\n\n${ROUTINE_LINE}" 'both markers, interactive first -> interactive wins'

# Markdown-bold text is NOT a marker line. `[\s>*\-]*` accepted `**` as a prefix, so a bolded literal
# in ordinary prose classified as a disclosure — the same false-positive family as the mid-sentence
# and fenced cases, and the reason the contract says the literals carry no emphasis (CodeRabbit).
expect_class none '**Generated with [Claude Code](https://x)**' 'BOLD interactive text is not a marker'
expect_class none '**Generated by the Agentic Engineer**' 'BOLD routine text is not a marker'

# THE ACCEPTED COST, pinned deliberately so a later round cannot read it as a bug and "fix" it. With
# no fence state, a body that FENCES an example of the interactive literal classifies `interactive`
# and parks itself HANDS-OFF. That is the CHEAP direction -- our own PR waits for a human -- and its
# measured incidence across 1029 portfolio bodies (2026-08-11) is 0. Six review rounds each found one
# more container spelling past a delimiter-aware detector; deleting these fixtures is how that
# enumeration restarts, so they state the trade instead of hiding it.
expect_class interactive "${ROUTINE_LINE}\n\n\`\`\`\n${INTER_LINE}\n\`\`\`" 'a FENCED interactive example still classifies interactive (accepted cost)'
expect_class interactive "${ROUTINE_LINE}\n\n> \`\`\`markdown\n> > \xf0\x9f\xa4\x96 Generated with [Claude Code](https://x)\n> \`\`\`" 'a fence nested in a blockquote suppresses nothing'

# THE DIRECTION THAT MATTERS: a fence must never swallow a REAL trailing marker, because that drives
# the maintainer's PR. Each of these was a live defect under some fence implementation -- an unclosed
# fence, a mixed delimiter, a shorter inner run -- and all three are now structurally unreachable,
# which is the point of removing the state machine rather than repairing it a seventh time.
expect_class interactive "${ROUTINE_LINE}\n\n\`\`\`\nx\n\`\`\`\n${INTER_LINE}" 'a marker after a closed fence counts'
expect_class interactive "${ROUTINE_LINE}\n\n\`\`\`\nx\n${INTER_LINE}" 'an UNCLOSED fence cannot swallow a real trailing marker'
expect_class interactive "${ROUTINE_LINE}\n\n\`\`\`\n~~~\nx\n\`\`\`\n${INTER_LINE}" 'a mixed-delimiter body cannot swallow a real trailing marker'
expect_class interactive "${ROUTINE_LINE}\n\n\`\`\`\`\n\`\`\`\nx\n\`\`\`\n\`\`\`\`\n${INTER_LINE}" 'a nested shorter run cannot swallow a real trailing marker'

# A fence TOKEN is not itself a marker line. Without this, a matcher that stopped distinguishing
# delimiters from content would still pass everything above.
expect_class none "\`\`\`\n\`\`\`\n~~~\n~~~" 'fence tokens alone carry no marker'

# INDENTED CODE BLOCK -- four or more spaces at the current depth is Markdown's literal-text form and
# carries no marker. One of the two rules that REMAIN, because it serves the matcher.
# The marker here is BARE -- no `>` in front. With a blockquoted marker the split stops at the
# indentation cap before it would consume the `>`, so the line fails to match for that reason
# instead and the assertion passes with the code-block skip deleted -- measured vacuous.
expect_class routine "${ROUTINE_LINE}\n\nExample:\n\n    \xf0\x9f\xa4\x96 Generated with [Claude Code](https://x)" 'a four-space indented code block is not a marker line'
# A tab counts as four columns, so the cap reaches it too.
expect_class routine "${ROUTINE_LINE}\n\nExample:\n\n\t\xf0\x9f\xa4\x96 Generated with [Claude Code](https://x)" 'a tab-indented code block is not a marker line'
# Negative control: three spaces is alignment, not code. Without it the cap swallows every indented
# line and discards a REAL marker -- the direction that costs the maintainer's PR.
expect_class interactive "${ROUTINE_LINE}\n\n   ${INTER_LINE}" 'three spaces is alignment: the marker still counts'
# A tab is the blockquote's separator, not content indentation. Counting it as four columns would
# hide a REAL interactive marker -- the direction that costs the maintainer's PR, not just a parked one.
expect_class interactive "${ROUTINE_LINE}\n\n>\t\xf0\x9f\xa4\x96 Generated with [Claude Code](https://x)" 'a tab-separated blockquote marker still counts'
# The SAME hazard one container over. The blockquote branch consumed its separator and the list
# branch did not, so a tab-separated LIST marker hit the four-column cap and the disclosure was
# discarded -- the maintainer's PR reading as ours. A rule applied to one container and not its
# sibling is the recurring shape here, so this fixture pins the pair together.
expect_class interactive "${ROUTINE_LINE}\n\n-\t\xf0\x9f\xa4\x96 Generated with [Claude Code](https://x)" 'a tab-separated LIST marker still counts'

echo "portfolio surveyor contract: all assertions passed"

# ── the four ownership-signal defects Codex found on #2723 ────────────────────────────────────────
# All four share one shape: a takeover decision resting on a value that is either unreadable, not
# actually fetched, or produced by the acting run itself. Each is pinned in the surface that has to
# carry it, and each fails on its own.
constitution_flat="$(tr '\n' ' ' <"${constitution}" | tr -s ' ')"

# (1) The acting lane's own push must not read as a rival. Pin BOTH halves: the table row's exclusion,
#     and the survey field that makes it applicable without re-deriving the lane.
case "${constitution_flat}" in
*'within the last **~2h**, **by anyone but you**'*) ;;
*) fail "AGENTS.md active-work row still counts the acting lane's own push as someone else's" ;;
esac
#     The lane ALONE is not enough: it names a namespace shared with the Agent Improver, which is the
#     very case (2) below says must stay live. The consumer's rule is a match on branch and sha, so
#     the signal has to carry that identity rather than leaving it to be recovered from some other
#     field's payload — assert the complete emitted identity, never a lane-only token.
#     Bind this to EVERY emitted `active=` shape, not to the document. A flattened-document match is
#     satisfied by the explanatory prose above, so an `active=` template could regress to a lane-only
#     token while this assertion still passed — coverage that reads real and proves nothing. Compare
#     the count of lines emitting an `active=` template against those opening it with the complete
#     identity: any template that drops the branch+sha makes the two differ.
#     The needle is the identity ITSELF, not `active=<pushed:…` — the template opens with the
#     `none|` alternative so that the joined-signal grammar is expressible (a flat `<a|b|…|none>`
#     choice cannot say "emit every signal that holds"). Anchoring the needle to the old opening
#     would count zero and report every template as identity-less, which is a false failure; anchoring
#     it to the identity keeps the property this assertion actually guards — every emitted template
#     spells the complete branch+sha, never a lane-only token.
active_templates=$(grep -c 'active=<' "${surveyor}" || true)
active_with_identity=$(grep -c 'pushed:<age>@<lane>:<headRefName>@<headRefOid>|' "${surveyor}" || true)
if [ "${active_templates}" -eq 0 ]; then
  fail "no active= template found in the surveyor, so the push-identity assertion would be vacuous"
fi
if [ "${active_templates}" -ne "${active_with_identity}" ]; then
  fail "an active= template omits the branch+sha identity (${active_with_identity}/${active_templates} carry it), so the consumer cannot attribute a push to its own run"
fi
case "${surveyor_flat}" in
*'The branch and sha are part of the SIGNAL, not left to be cross-referenced'*) ;;
*) fail "the surveyor does not state that the push identity travels in the signal itself" ;;
esac
#     NEGATIVE assertion: the retired lane-plus-creation-record discount must not survive alongside
#     the branch+sha rule. Carrying both is worse than carrying only the old one, because a consumer
#     may follow either — and the lane is SHARED with the Agent Improver, so the retired form
#     authorises discounting a live sibling push and writing over active work.
#     Match the AUTHORISING CONSTRUCTION, not one sentence — a reworded grant would otherwise pass.
#     Note the phrase "creation record" alone cannot be blacklisted: the document uses it correctly in
#     the prohibition that explains WHY the lane is insufficient, so keying on it would fail on
#     compliant text. Key on a discount being GRANTED by namespace or creation record instead.
for retired_grant in \
  'discounts a signal from its **own** namespace when its creation record covers that PR' \
  'creation record covers that PR' \
  'own namespace, and my creation record' \
  'authorises discounting' \
  'authorizes discounting'; do
  case "${surveyor_flat}" in
  *"${retired_grant}"*)
    fail "the retired namespace-plus-creation-record discount is still authorised alongside the branch+sha rule (matched: ${retired_grant})"
    ;;
  esac
done
#     The positive binding above is the real protection: this negative is defence-in-depth and cannot
#     be made reword-proof by enumeration, which is why the discount condition is also asserted
#     positively below.
case "${surveyor_flat}" in
*'only when that exact branch and sha are ones THIS RUN pushed'*) ;;
*) fail "the surveyor does not scope the discount to what this run actually pushed" ;;
esac

# (2) `pushed:unknown` must be defined AND expiring — live-forever parks the PR, idle authorises a
#     takeover on data the survey admits it could not read.
case "${surveyor_flat}" in
*'counts as LIVE while the PR'*"own newest observable timestamp (\`updatedAt\`) is inside the ~2h window, and stops counting once that elapses"*) ;;
*) fail "the surveyor leaves pushed:unknown without an expiring ownership meaning" ;;
esac

# (3) A thread-only human reply must be read from the FLAT REST surface. Nesting `comments` inside the
#     GraphQL thread query paginates PER THREAD, so one cursor cannot drain it and a thread past 100
#     comments silently drops its newest — exactly where a live human reply sits. A bounded `first:`/
#     `last:` window has the same hole one size along, so the fix is the surface, not the page size.
case "${surveyor_flat}" in
*'repos/<owner>/<repo>/pulls/<n>/comments" --paginate'*) ;;
*) fail "the surveyor does not read thread replies from the flat, fully-drainable REST surface" ;;
esac
case "${surveyor_flat}" in
*'GraphQL paginates a nested connection **per thread**'*) ;;
*) fail "the surveyor does not record why nesting the comments connection is unsafe" ;;
esac
# ...and the SECOND consumer of that query. Narrowing the GraphQL thread query to `isResolved` broke
# the candidate-maintainer-comment path, which still said to take thread replies from it — recreating
# the same incomplete-data condition one section over. That path is the maintainer's control channel,
# so a dropped reply is direction never acted on, not merely a delayed takeover.
case "${surveyor_flat}" in
*'gh api "repos/devantler-tech/<repo>/pulls/<n>/comments" --paginate'*) ;;
*) fail "the candidate-comment path does not read thread replies from the flat REST endpoint" ;;
esac
case "${surveyor_flat}" in
*'Both other reads remain required — a maintainer steer can live in any of the three'*) ;;
*) fail "the candidate-comment path does not require ALL THREE candidate-comment surfaces" ;;
esac

# (4) `nothing_on_fire: true` alongside undeepened PRs asserts health the survey never measured.
case "${surveyor_flat}" in
*'nothing_on_fire: <true|false|unknown>'*) ;;
*) fail "the digest cannot express an unassessed portfolio" ;;
esac
case "${surveyor_flat}" in
*'false for a known CI/PR fire or any mandatory-query failure except the step-4 classifier and a cut-off issue search'*'unknown for classifier-only failure with no known fire'*"\`NOT-DEEPENED (budget)\`, \`NOT-DEEPENED (next-shard)\`, or \`DISCOVERY-TRUNCATED (prs, 300 cap)\` means unassessed fire evidence"*) ;;
*) fail "the digest does not preserve classifier-only unknown while keeping known fire, other mandatory failures, and unassessed PR coverage correctly ordered" ;;
esac
# A survey that tries to deepen the whole portfolio before returning can spend the complete dispatch
# on joins and deliver no candidate to the writer. Bound the expensive shard, preserve global UNKNOWN,
# and make the already-deepened rows explicitly usable instead of treating the remainder as a global
# mutation lock.
case "${surveyor_flat}" in
*'at most eight actionable PRs per digest'*) ;;
*) fail "the surveyor still attempts an unbounded all-PR deepening pass before returning" ;;
esac
case "${surveyor_flat}" in
*'After eight candidate deepening attempts, whether each join succeeded or failed'*) ;;
*) fail "failed joins can still evade the eight-candidate deepening bound" ;;
esac
case "${surveyor_flat}" in
*'NOT-DEEPENED (next-shard)'*) ;;
*) fail "the digest cannot distinguish deliberate bounded deferral from API-budget exhaustion" ;;
esac
case "${surveyor_flat}" in
*'deepened rows remain candidate-actionable'*) ;;
*) fail "the surveyor still lets an incomplete later shard freeze fully joined candidates" ;;
esac
case "${surveyor_flat}" in
*'issue descent remains blocked'*) ;;
*) fail "the surveyor can descend into issues while the higher-priority PR queue is incomplete" ;;
esac
# Truncated discovery is unassessed coverage exactly as an undeepened PR is, so both must drive the
# health field — but only the PR one. Pinning the issue row's EXCLUSION matters as much: issues are
# rungs 2-4, so letting them set `unknown` would report a backlog gap as portfolio breakage and pin
# the ladder at rung 0 on every survey above the cap.
case "${surveyor_flat}" in
*'the issue-truncation row never affects this field'*) ;;
*) fail "truncated issue discovery may still drive nothing_on_fire, mislabelling a backlog gap as breakage" ;;
esac
# The rows themselves must exist in the emitted grammar, or the fallback above requires output the
# digest has no shape for — the same promised-but-unemittable defect this round is closing elsewhere.
for truncation_row in 'DISCOVERY-TRUNCATED (prs, 300 cap)' 'DISCOVERY-TRUNCATED (issues, 300 cap)'; do
  case "${surveyor_flat}" in
  *"- ${truncation_row}"*) ;;
  *) fail "the digest grammar defines no ${truncation_row} row, so truncation cannot be reported" ;;
  esac
done

echo "portfolio surveyor contract: ownership-signal assertions passed"

# ── Signals the grammar PROMISED that no implementation could actually emit ───────────────────────
# Each of these is the same defect shape: a rule elsewhere requires a value, and the emitted grammar
# has no alternative for it — so a conforming implementation must either break the grammar or drop
# the signal. Dropping reads as `active=none`, which authorises exactly the takeover the signal
# exists to prevent. Assert against the EMITTED templates, never the prose describing them: the
# explanatory paragraphs contain these tokens too, so a flat-document match passes while every
# template omits them (that is how the identity token stayed inert for weeks).

# (6) `pushed:unknown@<updatedAt-age>` — required whenever fork activity is unreadable.
active_templates=$(grep -c 'active=<' "${surveyor}" || true)
active_with_unknown=$(grep 'active=<' "${surveyor}" | grep -cF 'pushed:unknown@<updatedAt-age>' || true)
if [ "${active_templates}" -eq 0 ]; then
  fail "no active= template found in the surveyor, so the pushed:unknown assertion would be vacuous"
fi
if [ "${active_templates}" -ne "${active_with_unknown}" ]; then
  fail "an active= template omits pushed:unknown@<updatedAt-age> (${active_with_unknown}/${active_templates} carry it), so the surveyor must break its own grammar or collapse an unreadable push to none"
fi

# (6a) `active=` carries EVERY signal that holds, not the strongest one. The template's `|` reads as
#      a choice, and a one-of encoding is lossy for an any-of test whose consumer DISCOUNTS some
#      alternatives: the orchestrator discards `pushed:` when the branch and SHA are its own, so a
#      row that emitted only the push collapses to unowned and a concurrent human-comment signal —
#      true at the same instant, never emitted — is gone. That authorises the takeover the signal
#      exists to prevent, which is the same defect shape as (6), one level up.
case "${surveyor_flat}" in
*"emit EVERY signal that holds, \`+\`-joined"*) ;;
*) fail "the active= field does not state that every holding signal is emitted, so a one-of encoding can drop a live signal the consumer needed" ;;
esac
case "${surveyor_flat}" in
*'the consumer discounts some of them'*) ;;
*) fail "the active= field does not say the consumer discounts some alternatives, which is why a strongest-only encoding is lossy" ;;
esac

# (6b) The deepened read must refresh the two fields that are NOT derivable from the head SHA.
#      `updatedAt` backs `pushed:unknown@<updatedAt-age>`, which on a fork (where push activity is
#      deliberately unread) is the only activity evidence there is; `title` feeds the updater
#      branch/title predicate, and editing a title changes no SHA. Aging or classifying from the
#      org-search snapshot therefore stays wrong for as long as the survey runs, while every
#      head-derived field looks correctly refreshed.
deepen_read=$(grep -F 'gh pr view <n> --repo devantler-tech/<repo> --json number,state' "${surveyor}" || true)
if [ -z "${deepen_read}" ]; then
  fail "the deepened per-PR read was not found, so the field-list assertions would be vacuous"
fi
for _field in updatedAt title; do
  case "${deepen_read}" in
  *",${_field},"*) ;;
  *) fail "the deepened per-PR read omits ${_field}, so a value that changes without the head SHA is consumed from the stale org-search snapshot" ;;
  esac
done
case "${surveyor_flat}" in
*'SUPERSEDES the org-search value'*) ;;
*) fail "the surveyor does not state that deepened fields supersede the org-search snapshot" ;;
esac

# (7) A same-repository branch outside the registered agent namespaces (`deps/agent-skills-update`, a
#     release branch) had NO legal <lane> value, though those PRs are inside the takeover test.
case "${surveyor_flat}" in
*"\`base\` for any other same-repository branch"*) ;;
*) fail "the surveyor defines no lane token for a same-repo branch outside the agent namespaces, so a trusted-bot push cannot be reported" ;;
esac

# (8) `merge-group:` was unreachable: the queue's checks run on a synthetic ref, so neither
#     statusCheckRollup nor autoMergeRequest can supply it, and no query was prescribed.
case "${surveyor_flat}" in
*'mergeQueue(branch:"main")'*) ;;
*) fail "the surveyor promises a merge-group signal but prescribes no query that can produce it" ;;
esac
case "${surveyor_flat}" in
*"\`autoMergeRequest\` stays **\`null\` while queued**"*) ;;
*) fail "the surveyor does not record why autoMergeRequest cannot stand in for the merge-queue read" ;;
esac

# (9) Truncated discovery must not claim a fire nobody observed. `false` asserts live breakage, which
#     pins the ladder at rung 0 on every survey while the portfolio sits above the cap; and truncated
#     ISSUE discovery is lower-rung work that must not touch the health field at all.
case "${surveyor_flat}" in
*"\`DISCOVERY-TRUNCATED (prs, 300 cap)\` and set \`nothing_on_fire: unknown\`"*) ;;
*) fail "truncated PR discovery still claims an observed fire instead of an unassessed portfolio" ;;
esac
case "${surveyor_flat}" in
*"Truncated ISSUE discovery is reported SEPARATELY and never touches \`nothing_on_fire\` at all"*) ;;
*) fail "truncated issue discovery still feeds the health field, mislabelling a backlog gap as breakage" ;;
esac

# (10) The fork-activity read is an authenticated GET against a repository OUTSIDE the portfolio,
#      which this agent's own Portfolio-only rule and the constitutional boundary both forbid even
#      read-only. The signal is not worth the breach, and it does not have to be: `pushed:unknown`
#      is defined as EXPIRING, so a fork degrades to a weaker self-clearing value rather than either
#      an unauthorized read or a permanent park.
case "${surveyor_flat}" in
*'NEVER a fork'*) ;;
*) fail "the surveyor may still read a fork's activity, breaching the portfolio boundary" ;;
esac
case "${surveyor_flat}" in
*"compare the owner to \`devantler-tech\`, and read activity"*) ;;
*) fail "the surveyor does not gate the activity read on the head repo being in-scope" ;;
esac

echo "portfolio surveyor contract: promised-but-unemittable signal assertions passed"

# ── Codex's round on the same signals: three ways a takeover decision can still be wrong ──────────
# (5) The flat-endpoint read must KEEP THE BODY. Login+timestamp cannot separate the maintainer from
#     an agent instance — they share the `devantler` login — and this signal is defined as the newest
#     HUMAN comment, so without a body there is no disclosure marker to apply and an agent's own
#     inline reply parks the PR against a signal the routine produced itself.
case "${surveyor_flat}" in
*'\(.user.login)\t\(.created_at)\t\(.pull_request_review_id)\t\(.in_reply_to_id)\t\(.body)'*) ;;
*) fail "the flat comment read discards the body, its parent review id or its reply marker, so the disclosure test cannot be applied" ;;
esac

# (5b) An inline review comment carries no disclosure of its own — a review round puts it on the
#      review BODY and opens each inline comment with its severity token — so judging the comment by
#      its own body reads the engineer's self-review as maintainer direction, and on the active-work
#      side parks the PR behind a "human" comment the routine wrote (monorepo#2835). Pin parent-review
#      attribution in both consumers and its one-way asymmetry.
case "${surveyor_flat}" in
*'attributing an inline comment by its **parent review**'*) ;;
*) fail "the active-work human-comment read does not attribute an inline comment by its parent review (monorepo#2835)" ;;
esac
case "${surveyor_flat}" in
*'🔴 **An inline comment is attributed by its PARENT REVIEW** (monorepo#2835)'*) ;;
*) fail "the candidate-comment sweep does not attribute an inline comment by its parent review (monorepo#2835)" ;;
esac
# shellcheck disable=SC2016 # Backticks are literal Markdown contract text.
case "${surveyor_flat}" in
*'When the review named by its `pull_request_review_id` is by the same login and its body carries that prefix, a top-level comment is agent output;'*) ;;
*) fail "parent-review attribution is not bound to the same login and the structural disclosure prefix" ;;
esac
# A maintainer reply inside a thread the agent opened must not inherit the agent's review disclosure.
# shellcheck disable=SC2016 # Backticks are literal Markdown contract text.
case "${surveyor_flat}" in
*'a reply (`in_reply_to_id` set) is judged by its own body.'*) ;;
*) fail "a reply inherits its thread's parent-review disclosure, so a maintainer reply in an agent thread reads as agent output" ;;
esac
case "${surveyor_flat}" in
*'An absent or undisclosed parent leaves the comment to the checks here — this only ever moves a comment from maintainer to agent.'*) ;;
*) fail "parent-review attribution does not preserve the one-way asymmetry (an undisclosed parent must never demote a maintainer comment)" ;;
esac

# (6) A lane is NOT one writer: the Agent Improver shares each machine-local namespace, so discounting
#     a push on lane + creation record alone discards a live SIBLING push and licenses writing over
#     work in progress.
case "${surveyor_flat}" in
*'match it against the pushes you made this run'*) ;;
*) fail "the own-push discount keys on the lane rather than on what this run actually pushed" ;;
esac
case "${constitution_flat}" in
*'Lane membership is not enough, because a lane is not one writer'*) ;;
*) fail "AGENTS.md lets lane membership alone discount a push, discarding sibling activity" ;;
esac

# (7) `--match-head-commit` pins the ARMING, not the later auto-merge, so the widest exposure window
#     is unprotected. The contract previously claimed the pin closed it; that claim was withdrawn.
case "${constitution_flat}" in
*'the thing being allowed is the **arming**, not the later merge'*) ;;
*) fail "AGENTS.md does not state that --match-head-commit fails to cover the auto-merge window" ;;
esac
case "${constitution_flat}" in
*'the arming is never the completion'*) ;;
*) fail "AGENTS.md does not require confirming what actually landed after arming auto-merge" ;;
esac

echo "portfolio surveyor contract: takeover-signal round-2 assertions passed"

# (8) The post-arm confirmation must compare `headRefOid`, never `mergeCommit`. `mergeCommit` names the
#     commit created ON THE BASE, a different object from the head that merged under EVERY strategy —
#     a squash condenses the branch into a new commit, a merge commit is new by definition, a rebase
#     rewrites what it replays, and the merge-queue path deliberately drops `--squash` and lets the
#     queue choose — measured on this repo's own #2795, head `789ac1145e…` -> merge `9c7a132930…`.
#     Keying the check on it would fire on every valid merge, and a guard that always fires is one
#     people learn to ignore.
case "${constitution_flat}" in
*"compare **\`headRefOid\`** to"*) ;;
*) fail "the post-arm confirmation does not compare headRefOid" ;;
esac
case "${constitution_flat}" in
*"Compare \`headRefOid\`, not \`mergeCommit\`"*) ;;
*) fail "the contract does not warn that mergeCommit is not a source-head identity field" ;;
esac

# (9) …and it must WAIT for `state: MERGED`. Read straight after arming — the natural next step —
#     the PR is still OPEN carrying the head just evaluated, so the SHAs match and the check reports
#     success at the one moment it cannot have observed the merge. That is worse than no check: it
#     manufactures a passing record for precisely the window the guard covers. The merge can also
#     land after the run ends, and a merged PR leaves the open-PR enumeration, so an unconfirmed
#     arming is never revisited unless it is carried forward explicitly.
case "${constitution_flat}" in
*"The comparison counts only once \`state\` reads \`MERGED\`"*) ;;
*) fail "the post-arm confirmation can be satisfied by a read taken while the PR is still OPEN" ;;
esac
case "${constitution_flat}" in
*'no longer contains it'*) ;;
*) fail "the contract does not require carrying an unconfirmed arming forward past the open-PR enumeration" ;;
esac

# (10) A review-waived (exit-0) programmed PR is NEVER merged with `--auto`, even though botantler-1
#      and botantler-2 are `--auto` authors since 2026-11-24 (they replaced the deleted ksail-bot).
#      Its waiver comes from what the classifier returned for a SPECIFIC COMMIT, and `--auto`
#      carries no condition forward: it defers the merge and re-evaluates nothing, so an updater push
#      during that window lands a head the classifier never ran on, possibly one that needs the very
#      review the exit-0 path waives. The head pin does not help: it gates the arming, not the later
#      merge, so the post-arm check only detects the breach after it reaches `main`. The three
#      eligible authors are eligible by AUTHOR, which a later head cannot change — which is exactly
#      why this one merges directly at the head it was evaluated on instead.
#
#      Assert the EXCLUSION, not a phrasing of the direct-merge outcome. The predecessor of this
#      assertion pinned "merges DIRECTLY … never with `--auto`" while the contract's own author
#      matrix, two sentences earlier, still listed the updater among four `--auto`-eligible authors —
#      so the contract contradicted itself and this guard stayed green over it, and the deployed
#      overlay went on authorising the arming. The exclusion is the property; the merge command is
#      its consequence and is pinned separately below.
case "${constitution_flat}" in
*"A review-waived (exit-0) programmed PR is never merged with \`--auto\`"*) ;;
*) fail "a conditional classifier exemption may still be armed with --auto and inherited by an unevaluated head" ;;
esac
case "${constitution_flat}" in
*'re-run the classifier at the current head'*) ;;
*) fail "the contract does not require re-running the classifier at the head it actually merges" ;;
esac
# The reason must be stated for ANY strategy, not just squash. An earlier version said "every merge
# here is a squash", which contradicts the merge-queue section below it — that path deliberately drops
# `--squash` because the queue picks the strategy — and would have left the check looking optional
# wherever the claim visibly did not hold.
case "${constitution_flat}" in
*'not a source-head identity field under any merge strategy'*) ;;
*) fail "the mergeCommit warning is scoped to one merge strategy, so it does not cover merge-queue repos" ;;
esac
case "${constitution_flat}" in
*"\`--squash\` is deliberately dropped because the queue chooses the strategy"*) ;;
*) fail "the contract does not reconcile the mergeCommit rule with the merge-queue path" ;;
esac

echo "portfolio surveyor contract: post-arm confirmation assertions passed"

# A consumer requirement with no producer is not a requirement. Both assertions below pin the
# SURVEYOR side of a rule the maintenance skill and the constitution already state, because that is
# the half a prose edit silently drops: the consumer reads a field the digest never emits, or
# promises a blocker over a discovery pass that cannot see it.

# An EVICTED PR is the opposite of an owned one — nothing holds it and repairing it is the run's job —
# so the completed merge_group conclusion cannot ride on `active=`, which means "leave it alone".
# The queue's checks run on a synthetic ref, so no head-level rollup can substitute.
case "${surveyor_flat}" in
*'merge_group_result=<conclusion>@<runId>@<runCreatedAt>'*) ;;
*) fail "the surveyor emits no completed merge_group result, so an eviction is invisible to the consumer that requires it" ;;
esac
case "${surveyor_flat}" in
*'emitted whether or not the PR is currently queued'*) ;;
*) fail "the completed merge_group result is not required independently of the ownership signal" ;;
esac
grep -Fq 'merge_group_result=' "${surveyor}" ||
  fail "the digest row grammar carries no merge_group_result field for the consumer to read"

# The persistent maintainer-blocker promise covers every PR the orchestrator drives, so scoping the
# discovery pass to `devantler`-authored PRs leaves it unenforceable on bot and external PRs: after
# the generic ~2h activity signal lapses, a live `do not merge` disappears from the digest entirely.
case "${surveyor_flat}" in
*'The open-PR half is author-agnostic'*) ;;
*) fail "maintainer-comment discovery is still author-scoped, so a blocker on a bot or external PR is never surfaced" ;;
esac
case "${surveyor_flat}" in
*'every actionable open PR already enumerated for the pentad'*) ;;
*) fail "the widened maintainer-comment sweep does not reuse the enumerated pentad set" ;;
esac

echo "portfolio surveyor contract: producer-for-every-consumer assertions passed"

# One field, one spelling. The producer prose, the consumer skill and every digest row must name the
# completed merge_group result identically, or the surveyor cannot satisfy both and a consumer
# following the other spelling reads nothing where an eviction was reported.
grep -Fq 'merge-group-result' "${surveyor}" &&
  fail "the surveyor still carries a second spelling of the merge_group result field"
grep -Fq 'merge-group-result' "${maintenance_skill}" &&
  fail "the maintenance skill still carries a second spelling of the merge_group result field"

# The external/Copilot row is swept and merged like any other, so it needs the two signals that
# persist past the generic ~2h activity window: an eviction (invisible in the head pentad, since the
# queue runs on a synthetic ref) and a human CHANGES_REQUESTED (not a candidate-maintainer-comment
# surface). Omitting either lets the row read ready over a live block.
external_row="$(grep -F 'EXTERNAL/Copilot — NEVER-RUN-LOCALLY' "${surveyor}" || true)"
[ -n "${external_row}" ] || fail "the external/Copilot digest row is missing entirely"
case "${external_row}" in
*'merge_group_result=<<conclusion>@<runId>@<runCreatedAt>|stale@<runId>|none>'*) ;;
*) fail "the external/Copilot row omits merge_group_result, so an eviction there is invisible" ;;
esac
case "${external_row}" in
*'rd=<APPROVED|CHANGES_REQUESTED:'*) ;;
*) fail "the external/Copilot row omits rd=, so a human CHANGES_REQUESTED is lost once the activity window expires" ;;
esac

# A merge queue changes the strategy, never the closed three-author `--auto` list.
case "${constitution_flat}" in
*"A merge queue does not widen who may use \`--auto\`"*) ;;
*) fail "the merge-queue path can still push a non-App author through auto-merge" ;;
esac

# The surveyor must not re-promise the updater auto-merge eligibility the contract withdrew.
case "${surveyor_flat}" in
*"a review-waived PR is never merged with \`--auto\`"*) ;;
*) fail "the surveyor does not record that the exit-0 updater exemption excludes auto-merge" ;;
esac

echo "portfolio surveyor contract: round-8 field-consistency assertions passed"

# A merge_group run is correlated by `pr-<n>`, which survives every push — so without binding the
# result to WHEN it ran, the newest completed run keeps reporting an eviction the PR has already
# answered, and the consumer re-diagnoses or blocks a ready PR on every run.
case "${surveyor_flat}" in
*'Bind the result to WHEN it ran'*) ;;
*) fail "the merge_group result is not bound in time, so a repaired eviction blocks forever" ;;
esac

# ...and the reason it is bound in TIME rather than by head: a merge_group run's `headSha` is the
# synthetic queue commit, never the contributing PR's head (measured on platform#3035 — run
# head_sha 977218004e, queue branch pr-3035-56536122b2, PR headRefOid c8d669236f: three distinct
# objects). A `headSha == headRefOid` test therefore reports EVERY completed run as stale, hiding
# the queue failures this field exists to surface and re-permitting the blind re-queue.
case "${surveyor_flat}" in
*'is NOT the contributing PR'*'head'*) ;;
*) fail "the surveyor does not record that merge_group headSha is the synthetic queue commit, so the stale test can be rebuilt on it" ;;
esac

# A top-level COMMENTED review body is neither an issue comment nor an inline comment, so the two
# prescribed reads miss a maintainer `do not merge` entirely; it then carries only the expiring
# activity signal and no rd=CHANGES_REQUESTED, and the PR merges over a live instruction.
case "${surveyor_flat}" in
*'THREE surfaces, not two'*) ;;
*) fail "maintainer review BODIES are still unswept, so a persistent requirement there expires silently" ;;
esac

# behaviour_observed gates an external PR's merge, and the deepening read cannot tell whether a green
# check exercised the change — so a guess is either an unobserved merge or a parked contribution.
case "${surveyor_flat}" in
*"Name the EVIDENCE, or emit \`unknown\`"*) ;;
*) fail "behaviour_observed can still be guessed from data that cannot support the classification" ;;
esac

# A title edit changes no commit, so the head pin cannot catch it — and the squash subject is the title.
case "${constitution_flat}" in
*"\`title\` is in that list because the head pin does not cover it"*) ;;
*) fail "the merge preflight does not re-validate the title, so a late edit can corrupt the changelog" ;;
esac

# The bundled definition replaced "Drop hits from archived repos" with the residual-scope rule:
# `residual = primary \ typed` inherits the LEFT operand's scope, so filtering the raw TYPE sweep can
# never remove an out-of-scope row from the residual — the PRIMARY enumeration is the one at fault.
# This overlay carried a MORE SPECIFIC copy of the superseded instruction, and the more specific local
# rule is the one a reader follows, so advancing the pin alone left the defect live and pointed the
# fix at the operand that cannot cause it. The positive assertion is FIRST on purpose: an absence
# check alone passes vacuously on a truncated or clobbered overlay.
grep -Fq 'Residual scoping follows the bundled definition, not this overlay' "${surveyor}" ||
  fail "the surveyor overlay no longer defers residual scoping to the bundled definition"
if grep -Fq 'Drop hits from archived repos' "${surveyor}"; then
  fail "the surveyor overlay has reacquired the superseded archived-drop instruction, which sends the residual fix to the operand that cannot cause the defect"
fi

echo "portfolio surveyor contract: round-9 evidence-and-staleness assertions passed"

# ── Round 10: the forge guard's admitted call shape must be in the definition the surveyor LOADS ──
# Measured 2026-09-03 (monorepo#3179): 28 of 29 root-session surveyor dispatches since 2026-09-02T12Z
# resolved `subagent_type: portfolio-surveyor` to THIS overlay, so the admitted-shape bullet that
# agent-plugins#182 added to the PLUGIN definition never reached the calling path, and the five deny
# families it targets stayed flat at ~5.5-5.8 per dispatch. The rule is pinned here, inside the Safety
# block, because that block is what the dispatched definition actually carries. The block is extracted
# between its own heading and the next, so the assertions track the section rather than line numbers;
# an empty extraction is rejected FIRST because a checker whose input is empty proves nothing.
_safety_block=$(sed -n '/^## Safety (non-negotiable)/,/^## Survey/p' "${surveyor}")
[ -n "${_safety_block}" ] ||
  fail "portfolio-surveyor.md must keep an extractable '## Safety (non-negotiable)' block (#3179)"
grep -Fq 'Every forge read is one command in one call.' <<<"${_safety_block}" ||
  fail "portfolio-surveyor.md Safety block must carry the admitted-call-shape rule 'Every forge read is one command in one call.' (#3179)"
# The rule must name the denied idioms AND the admitted substitute; a rule that only forbids leaves the
# surveyor to guess, which is the guard's own failure mode ("fail with the fix").
grep -Fq 'never redirect to a scratch file' <<<"${_safety_block}" ||
  fail "the admitted-call-shape rule must name the in-band substitute for redirection (#3179)"
grep -Fq 'Take every timestamp from a payload you already read' <<<"${_safety_block}" ||
  fail "the admitted-call-shape rule must tell the surveyor to take timestamps from payloads, never from \`date\` (#3179)"
grep -Fq 'never work around the guard' <<<"${_safety_block}" ||
  fail "the admitted-call-shape rule must end on reissuing in the admitted shape, never working around the guard (#3179)"
# The four phrases above pin the rule's existence and its "fail with the fix" framing; they do NOT pin
# every clause the guard enforces. A later edit could drop the `for`-loop, `date`, `grep -oE`/`xargs`,
# or in-band-reduction clause and round 10 would still pass, so the rule would silently stop naming
# the exact shapes that cost reads. Each required clause is asserted on its own, so the failure names
# the clause that went missing rather than reporting the block as a whole.
_shape_clauses=(
  "output redirection, \`;\`, \`&\`, \`&&\`, a newline, command substitution"
  'leading program that is neither a forge command nor a reviewed helper'
  'Emit exactly one forge command per call'
  "reduce it in-band with \`--paginate\` and \`--jq\`"
  'a pipe into the allowlisted read-only'
  "pipes \`--paginate --slurp\` into the allowlisted \`jq\` instead"
  "\`gh\` refuses \`--slurp\`"
  "never a \`for\` loop"
  "Select with \`--jq\` rather than \`grep -oE\` or \`xargs\`"
  "mark the affected evidence \`QUERY-UNKNOWN\` and reissue in the"
)
for _clause in "${_shape_clauses[@]}"; do
  grep -Fq -- "${_clause}" <<<"${_safety_block}" ||
    fail "the admitted-call-shape rule must keep the clause '${_clause}' (#3179)"
done
unset _clause _shape_clauses
# Aggregation must stay inside jq (monorepo#3444). agent-plugins#228 added this rule to the PLUGIN
# definition, but all 11 `awk` guard denials measured over 7 days came from THIS overlay and none from
# the plugin path, so the pin bump alone would fix none of them. The reference command is pinned by
# its admitted shape and its two fail-closed errors: a copy that dropped either error would turn an
# incomplete or failed census into a clean-looking count.
_aggregation_clauses=(
  'Keep issue/type, assignment, automation-owner, and blocker aggregation inside the forge command'
  "\`awk\` is deliberately absent from the"
  'reissue it once'
  'gh api graphql --paginate --slurp'
  'error("QUERY-UNKNOWN: incomplete or malformed issue aggregation input")'
  'error("QUERY-UNKNOWN: issue aggregation query failed")'
)
for _clause in "${_aggregation_clauses[@]}"; do
  grep -Fq -- "${_clause}" <<<"${_safety_block}" ||
    fail "the Safety block must keep the jq-only aggregation clause '${_clause}' (#3444)"
done
unset _clause _aggregation_clauses
# The clauses above can be met by prose alone, so the executable pipeline is asserted on its own: the
# Fenced block after "is the reference shape" must hold one pipeline, beginning with the admitted
# forge read, piping into `jq`, and carrying both fail-closed branches. Physical line continuations
# and line breaks inside a quoted filter are part of the same shell command.
_aggregation_cmd=$(sed -n '/is the reference shape/,/^  ```$/p' <<<"${_safety_block}" |
  sed -n "/^  \`\`\`sh\$/,/^  \`\`\`\$/p" | sed '1d;$d')
[ -n "${_aggregation_cmd}" ] ||
  fail "the jq-only aggregation rule must keep its fenced reference command (#3444)"
awk '
  NR > 1 && !quoted && previous !~ /[\\|][ \t]*$/ { exit 1 }
  { line = $0; if (gsub(/\047/, "", line) % 2) quoted = !quoted; previous = $0 }
  END { if (quoted) exit 1 }
' <<<"${_aggregation_cmd}" ||
  fail "the aggregation reference block must hold exactly one pipeline (#3444)"
_aggregation_shape="${_aggregation_cmd//$'\\\n'/$'\n'}"
_aggregation_shape="$(tr '\n' ' ' <<<"${_aggregation_shape%\\}" | tr -s ' ')"
case "${_aggregation_shape}" in
" gh api graphql --paginate --slurp "*"| jq -ce '"*'error("QUERY-UNKNOWN: incomplete or malformed issue aggregation input")'*'error("QUERY-UNKNOWN: issue aggregation query failed")'*) ;;
*) fail "the aggregation reference command must be the admitted forge read piped into jq with both fail-closed branches (#3444)" ;;
esac
unset _aggregation_cmd
echo "portfolio surveyor contract: round-10 admitted-call-shape assertions passed"

# ------------------------------------------------------------------ round 11: a Portfolio-map product is never an infra exclusion
# `aws` became a product row in the Portfolio map (#3216) while the overlay's strategy-review
# exclusion still named it as org/infra, so an AWS repo with no `roadmap` issue would never surface
# as a strategy-review candidate. The overlay states that exclusion in MORE THAN ONE place — the
# strategy-review sweep and the live-set reconciliation note — and a stale name in either changes
# survey behaviour, so every statement is checked, not only the first. Statements are matched across
# line breaks, because the reconciliation note wraps its list.
_exclusion_lists="$(tr '\n' ' ' <"${surveyor}" | grep -o 'repos outside th[a-z]* map[^.]*\.' || true)"
_exclusion_count="$(printf '%s\n' "${_exclusion_lists}" | grep -c 'outside th' || true)"
[ "${_exclusion_count}" -ge 2 ] ||
  fail "expected at least two strategy-review exclusion statements in the overlay, found ${_exclusion_count} (round 11)"
_portfolio_map=$(sed -n '/^## Portfolio map$/,/^## Stack map$/p' "${constitution}")
[ -n "${_portfolio_map}" ] || fail 'missing canonical Portfolio map (round 11)'
nonproduct_exclusions_ok() {
  local repo
  for repo in $(printf '%s\n' "$1" | grep -o "\`[^\`]*\`" | tr -d '`' | LC_ALL=C sort -u); do
    if grep -Fq "\`devantler-tech/${repo}\`" <<<"${_portfolio_map}"; then return 1; fi
  done
}
nonproduct_exclusions_ok "${_exclusion_lists}" ||
  fail 'a strategy-review exclusion names a mapped product (round 11)'
# No live public non-product remains after retirement. Synthetic controls exercise
# the actual predicate without requiring a retired or private repository in prose.
_control_product=$(sed -n "s/^| [^|]* | \`devantler-tech\\/\\([^\`]*\\)\` |.*/\\1/p" <<<"${_portfolio_map}" | head -n 1)
[ -n "${_control_product}" ] || fail 'missing mapped-product control (round 11)'
nonproduct_exclusions_ok "\`synthetic-infra-fixture\`" || fail 'non-product control was rejected (round 11)'
if nonproduct_exclusions_ok "\`${_control_product}\`"; then
  fail 'mapped-product negative control was accepted (round 11)'
fi
_fallback_inventory=$(sed -n '/^Portfolio repos\./,/^Archived repos/p' "${surveyor}")
[ -n "${_fallback_inventory}" ] || fail 'missing fallback inventory (round 11)'
if grep -Fq "\`maintenance\`" <<<"${_fallback_inventory}"; then
  fail 'retired maintenance remains in the surveyor fallback inventory (round 11)'
fi
if grep -Fq "\`actions\`" <<<"${_fallback_inventory}"; then
  fail 'retired actions remains in the surveyor fallback inventory (round 11)'
fi
echo "portfolio surveyor contract: round-11 product-vs-infra exclusion assertions passed (${_exclusion_count} statements)"
unset _exclusion_lists _exclusion_count _control_product _fallback_inventory _portfolio_map

# ── Round 12: the CI classifier's flag-form argument shape must reach the loaded definition ───────
# Measured 2026-09-05 (agent-plugins#195): over 7 days, 3 of the 19 surveyor dispatches that reached
# `classify-default-branch-ci-runs.sh` invoked it POSITIONALLY (`OWNER/REPO main <sha>`) and lost
# 24 reads to the forge guard's `not the guarded remote-mode shape` denial — 22 in one dispatch,
# fanned across every repository, after which the survey reported `nothing_on_fire: unknown`. The
# plugin definition named the three VALUES without the FLAGS that carry them; agent-plugins#197 fixed
# that upstream. This overlay's step 4 defers to "the generic role" for the invocation, and 19 of 20
# classifier-calling dispatches read THIS file rather than the plugin agent, so the sentence is ported
# here verbatim (the #3179/#3207 precedent). Extracted by its own numbered heading so the assertions
# track the step rather than line numbers; an empty extraction is rejected FIRST.
_ci_step=$(sed -n "/^4\\. \\*\\*CI red on \`main\` — deployment delta only\\.\\*\\*/,/^   \\*\\*Split GitHub-MANAGED runs/p" "${surveyor}")
[ -n "${_ci_step}" ] ||
  fail "portfolio-surveyor.md must keep an extractable step '4. **CI red on \`main\` — deployment delta only.**' (#195)"
# Flattened before matching: the ported sentence wraps at 100 columns, so a phrase can straddle a line
# break and a raw-block grep would read a present clause as missing.
_ci_step=$(tr "\n" " " <<<"${_ci_step}" | tr -s "[:space:]" " ")
grep -Fq -- '--repo OWNER/REPO --branch BRANCH --head-sha FULL_SHA' <<<"${_ci_step}" ||
  fail "step 4 must name the classifier's flag-form argument shape '--repo OWNER/REPO --branch BRANCH --head-sha FULL_SHA' — naming only the values is what callers rendered positionally (agent-plugins#195)"
grep -Fq "is denied as \`not the guarded remote-mode shape\`" <<<"${_ci_step}" ||
  fail "step 4 must say the positional classifier form is DENIED by the guard, so a caller does not read the flag form as one option among two (agent-plugins#195)"
grep -Fq 'the helper itself exits 2 on it' <<<"${_ci_step}" ||
  fail "step 4 must say the helper itself rejects the positional form — the guard is right, not a gap to work around (agent-plugins#195)"
# The flag form alone is not enough: the guard admits only the exact installed sibling PATH, so a
# literal copy of a bare `classify-default-branch-ci-runs.sh …` example is denied as "not a forge
# command" (Codex P1 on agent-plugins#197). Both halves are pinned on their own lines.
grep -Fq -- '<installed plugin>/scripts/classify-default-branch-ci-runs.sh --repo' <<<"${_ci_step}" ||
  fail "step 4 must prescribe the classifier by its resolved installed path, not a bare basename (agent-plugins#197, Codex P1)"
grep -Fq 'never a bare basename' <<<"${_ci_step}" ||
  fail "step 4 must say the guard admits only the exact installed sibling path — never a bare basename (agent-plugins#197, Codex P1)"
echo "portfolio surveyor contract: round-12 classifier-argument-shape assertions passed"

# ── Round 13: the classifier PATH-RESOLUTION procedure must reach the loaded definition ─────────
# Measured 2026-09-14 (monorepo#3338), surveyor sidechains 2026-09-06T02:52Z→2026-09-14T10:10Z: all
# 10 plugin-type dispatches resolved the classifier path from the guard's `classifier-path-json`
# hint, while 0 of 79 overlay-type dispatches did — 59 of them hunted `~/.claude/plugins` with
# `find`/`ls` instead (100 guard-denied calls) and 38 never reached the classifier at all. Round 12
# pinned the invocation SHAPE, but step 4 still deferred the resolution to "the generic role", which
# an overlay dispatch never loads. The plugin surveyor's procedure is ported verbatim; each clause is
# pinned on its own line so one missing sentence names itself.
grep -Fq "submit **one** bare \`classify-default-branch-ci-runs.sh\` probe through the active read-only guard" <<<"${_ci_step}" ||
  fail "step 4 must tell the caller to resolve the classifier path with ONE bare probe through the guard — without it overlay surveys hunt plugin directories (monorepo#3338)"
grep -Fq "the refusal carries one \`classifier-path-json:\` record" <<<"${_ci_step}" ||
  fail "step 4 must name the \`classifier-path-json:\` record the probe's refusal carries (monorepo#3338)"
grep -Fq 'quote the decoded path as one literal shell argument' <<<"${_ci_step}" ||
  fail "step 4 must say to decode the hint and quote the decoded path as one literal shell argument (monorepo#3338)"
grep -Fq 'and submit the resulting call through the same guard' <<<"${_ci_step}" ||
  fail "step 4 must say the resolved call is submitted through the SAME read-only guard — without it the resolved helper may run outside the guard (monorepo#3338, CodeRabbit)"
grep -Fq 'Never evaluate the record or reuse JSON double quotes as shell quoting' <<<"${_ci_step}" ||
  fail "step 4 must forbid evaluating the hint record — it is path data, not a command (monorepo#3338)"
grep -Fq "A missing, malformed, ambiguous, or unusable hint means \`QUERY-UNKNOWN\`; do not hunt directories or try other roots" <<<"${_ci_step}" ||
  fail "step 4 must fail closed on an unusable hint and forbid directory hunting (monorepo#3338)"
# The probe is only a denial where the surveyor guard runs. The Codex survey dispatch override runs
# this overlay INLINE with no surveyor-scoped guard, where a bare basename is an unguarded `PATH`
# lookup that yields no hint — so every repository would read `QUERY-UNKNOWN` (Codex P1 on
# monorepo#3339). The inline route must never probe and must resolve from the lane's own verified
# install instead, failing closed otherwise.
grep -Fq 'That probe is for a delegated surveyor dispatch only, where the read-only guard is active' <<<"${_ci_step}" ||
  fail "step 4 must scope the bare probe to a delegated surveyor dispatch where the guard is active (Codex P1, monorepo#3339)"
grep -Fq 'never submit the bare probe' <<<"${_ci_step}" ||
  fail "step 4 must forbid the bare probe in an unguarded inline survey — there it is a PATH lookup, not a denial (Codex P1, monorepo#3339)"
grep -Fq "and invoke \`<installed copy>/scripts/classify-default-branch-ci-runs.sh\`" <<<"${_ci_step}" ||
  fail "step 4 must name the inline route's full invocation path, \`<installed copy>/scripts/classify-default-branch-ci-runs.sh\` — the generic \`<installed plugin>\` form does not bind the lane's verified install (CodeRabbit P2, monorepo#3339)"
grep -Fq "reported with a \`CURRENT\` verdict" <<<"${_ci_step}" ||
  fail "step 4 must resolve the inline helper path only from the lane's CURRENT currency check (Codex P1, monorepo#3339)"
grep -Fq "no executable helper at exactly that path, means \`QUERY-UNKNOWN\`" <<<"${_ci_step}" ||
  fail "step 4 must fail closed when the inline install path does not hold an executable helper (Codex P1, monorepo#3339)"
# CURRENT-only made ANY drift in the lane's install switch the classifier off. Measured
# 2026-10-09T07Z→2026-10-10T10Z (monorepo#4095): the Codex install read DRIFT in 2 of 64 pinned files,
# both agent definitions, with every script reading `match`, and 18 of 27 Codex Engineer runs reported
# the survey or merge clearance held by that drift. The rule exists so the helper that runs is the
# reviewed one, and the per-file `match` lines of the same report prove exactly that. The proof must
# be POSITIVE: `--quiet` prints no per-file lines, so "no differing script line" alone would pass on
# a report that showed nothing. UNKNOWN and a differing script must still fail closed.
grep -Fq "A \`DRIFT\` report qualifies too when, run without \`--quiet\`, it prints \`match\` for that helper" <<<"${_ci_step}" ||
  fail "step 4 must let a DRIFT install serve the inline classifier when the report proves the helper itself matches the pin — otherwise a drift in prose files stops CI classification (monorepo#4095)"
grep -Fq "and for every other \`scripts/\` line" <<<"${_ci_step}" ||
  fail "step 4 must require every scripts/ line to match under DRIFT — the helper sources a sibling library (monorepo#4095)"
grep -Fq "Anything else, or no executable helper at exactly that path, means \`QUERY-UNKNOWN\`" <<<"${_ci_step}" ||
  fail "step 4 must keep UNKNOWN and a differing script as QUERY-UNKNOWN on the inline route (monorepo#4095)"
if grep -Fq 'Any other verdict, or no executable helper' <<<"${_ci_step}"; then
  fail "step 4 still carries the CURRENT-only sentence, which contradicts the DRIFT-with-matching-scripts route (monorepo#4095)"
fi
echo "portfolio surveyor contract: round-13 classifier-path-resolution assertions passed"

# Round 14 — a GitHub-managed red (`event: dynamic`, `path` under `dynamic/`) is not a repairable
# pentad failure: the per-PR pentad must classify it `managed-failing`, fail closed when the run
# cannot be joined, and keep `mergeState` as the independent gate (monorepo#2557, agent-plugins#219).
grep -Fq "is GitHub-managed: report \`managed-failing:X\`, never \`failing:X\`" "${surveyor}" ||
  fail "pentad (a) must report a GitHub-managed red as managed-failing, never failing (monorepo#2557)"
grep -Fq "unjoinable one stays \`failing:X\` (fail closed)" "${surveyor}" ||
  fail "pentad (a) must keep an unjoinable managed red as failing:X — fail closed (monorepo#2557)"
grep -Fq "\`managed-failing\` alone never makes a PR \`NEEDS-FIX\`" "${surveyor}" ||
  fail "pentad (a) must say managed-failing alone never makes a PR NEEDS-FIX (monorepo#2557)"
grep -Fq "no ordinary failing check (\`managed-failing\` alone does not count)" "${surveyor}" ||
  fail "review-ready must exclude managed-failing from the failing-check condition (monorepo#2557)"
_mf_lines=$(grep -Fc 'pentad: checks=<green|<missing:X|failing:X|pending:X|unverified:X|managed-failing:X>[+…]>,' "${surveyor}" || true)
[ "${_mf_lines}" -ge 2 ] ||
  fail "both trusted-bot digest lines must carry the managed-failing checks grammar, found ${_mf_lines} (monorepo#2557)"
echo "portfolio surveyor contract: round-14 managed-failing pentad assertions passed"

# Round 15 — step 4 states how to READ the classifier, so the three output cases it defines are
# pinned here. Round 13 covers how the helper is INVOKED and where its path resolves; neither
# answers what a caller does with what comes back, and that is the half that decides
# `nothing_on_fire`. The contract has exactly one green case, so a rule keyed to "not empty"
# would parse the helper's own `usage:` block as red runs (CodeRabbit, monorepo#3390/#3391).
# Re-extracted independently rather than reusing the round-12 `_ci_step`, so this round cannot
# pass because an earlier round happened to leave a stale value in scope.
_out_step=$(sed -n "/^4\\. \\*\\*CI red on \`main\` — deployment delta only\\.\\*\\*/,/^   \\*\\*Split GitHub-MANAGED runs/p" "${surveyor}")
[ -n "${_out_step}" ] ||
  fail "portfolio-surveyor.md must keep an extractable step '4. **CI red on \`main\` — deployment delta only.**' (monorepo#3390)"
# Flattened exactly as round 12 does: the verdict paragraphs wrap at 100 columns, so an
# unflattened grep reads a present clause as missing.
_out_step=$(tr "\n" " " <<<"${_out_step}" | tr -s "[:space:]" " ")
grep -Fq -- "Read the verdict from the helper's native tool result, never by capturing its exit status with shell syntax." <<<"${_out_step}" ||
  fail "step 4 must use the native tool result, not the guard-denied \`; echo \"EXIT=\$?\"\` idiom (monorepo#3390)"
grep -Fq '**Green.** An observed native process status 0 and completely empty output means there are no red runs on the branch.' <<<"${_out_step}" ||
  fail "step 4 must require both native process status 0 and empty output as the green case (monorepo#3390)"
grep -Fq "**Red runs.** Require observed native process status 0 and **well-formed TSV rows** with exactly nine tab-separated fields in helper order. Read the numeric \`workflow_id\`, red \`conclusion\` (\`failure\`, \`timed_out\`, or \`startup_failure\`), \`html_url\`, \`name\`, supported \`event\`, \`path\`, valid \`created_at\`, numeric \`run_id\`, and positive numeric \`run_attempt\`." <<<"${_out_step}" ||
  fail "step 4 must couple the complete nine-field TSV predicate to the red verdict (monorepo#3390, #3427)"
grep -Fq "**\`QUERY-UNKNOWN\`.** The helper failed for that repository on any nonzero or unavailable native process status or any other output, including mixed valid and malformed rows. Never report \`nothing_on_fire: true\` in that case." <<<"${_out_step}" ||
  fail "step 4 must route nonzero or unavailable status and malformed or mixed output to QUERY-UNKNOWN (monorepo#3390)"
grep -Fq 'never treat "not empty" as "red runs"' <<<"${_out_step}" ||
  fail "step 4 must require POSITIVE identification of red rows — the helper's \`usage:\` block is not empty and is not TSV (monorepo#3390)"
grep -Fq 'status 0 plus empty output stays the one green case' <<<"${_out_step}" ||
  fail "step 4 must state that status 0 plus empty output is the ONLY green case (monorepo#3390)"
echo "portfolio surveyor contract: round-15 classifier-output-contract assertions passed"

# ---------------------------------------------------------------------------
# Round 16 — the survey never reads a workflow LOG BODY, and the supported read
# is named. Rounds 13 and 15 cover how the classifier is invoked and how its
# result is read; neither says what to do once a run is known to be red. With no
# guidance, dispatches improvise `gh run view --log-failed`, which the read-only
# guard refuses outright — measured 9 denials across 7 of 122 surveyor dispatches
# over 7 days, on ksail, .github and ascoachingogvaner (monorepo#3420).
#
# The guard is RIGHT: a log dump is the raw volume this survey exists to keep out
# of the orchestrator's context, and the orchestrator's own session is unguarded.
# So the fix names the two allowed, compact `gh api` reads that carry the same
# answer — which dispatches already reach, but only by trial after being refused.
# Re-extracted independently so this round cannot pass on a stale earlier value.
_log_step=$(sed -n "/^4\\. \\*\\*CI red on \`main\` — deployment delta only\\.\\*\\*/,/^   \\*\\*Split GitHub-MANAGED runs/p" "${surveyor}")
[ -n "${_log_step}" ] ||
  fail "portfolio-surveyor.md must keep an extractable step '4. **CI red on \`main\` — deployment delta only.**' (monorepo#3420)"
_log_step=$(tr "\n" " " <<<"${_log_step}" | tr -s "[:space:]" " ")
grep -Fq -- "Never read a workflow LOG BODY" <<<"${_log_step}" ||
  fail "step 4 must forbid reading a workflow log body from the survey (monorepo#3420)"
for _flag in "--log-failed" "--log" "--job"; do
  grep -Fq -- "\`${_flag}\`" <<<"${_log_step}" ||
    fail "step 4 must name the denied flag \`${_flag}\` so the refusal is recognisable (monorepo#3420)"
done
grep -Fq 'actions/jobs/<job_id>' <<<"${_log_step}" ||
  fail "step 4 must prescribe the allowed jobs read that names the failing step (monorepo#3420)"
grep -Fq 'actions/runs/<run_id>/attempts/<run_attempt>/jobs' <<<"${_log_step}" ||
  fail "step 4 must bind job correlation to the classified run attempt (monorepo#3427)"
grep -Fq '["failure","timed_out","startup_failure"]' <<<"${_log_step}" ||
  fail "step 4 must preserve every classifier-red conclusion in job and step selection (monorepo#3427)"
grep -Fq '[.id,(.check_run_url|capture("/(?<id>[0-9]+)$").id)]' <<<"${_log_step}" ||
  fail "step 4 must extract the numeric check-run ID before emitting correlation rows (monorepo#3427)"
grep -Fq "A well-formed \`startup_failure\` row with zero returned jobs stays known-red" <<<"${_log_step}" ||
  fail "step 4 must preserve configuration startup failures that legitimately create no job (monorepo#3427)"
grep -Fq 'check-runs/<check_run_id>/annotations' <<<"${_log_step}" ||
  fail "step 4 must prescribe the allowed annotations read that carries the error text (monorepo#3420)"
grep -Fq 'select(.annotation_level=="failure")' <<<"${_log_step}" ||
  fail "step 4 must exclude warning and notice annotations from the failure digest (monorepo#3427)"
# The annotations endpoint pages at 30, so an unpaginated read returns a PARTIAL result that is
# indistinguishable from a complete one — the same fail-open this contract pins for review threads.
# Both list reads must paginate; the job-detail read returns one object and deliberately does not.
grep -Fq "**with \`--paginate\`**" <<<"${_log_step}" ||
  fail "step 4 must require --paginate on the annotations read, which pages at 30 (monorepo#3420)"
grep -Fq 'the orchestrator, whose own session is unguarded' <<<"${_log_step}" ||
  fail "step 4 must say WHERE a log read legitimately happens, or the boundary reads as a capability gap (monorepo#3420)"
echo "portfolio surveyor contract: round-16 log-scope assertions passed"

# Round 17 (monorepo#3466): EXECUTE the step-1 PR-body census rather than grep for its wording. A
# textual check stays green if the jq filter aborts on a bodyless PR (`null|scan` is a jq error, so
# the whole census returns nothing) or stops extracting a prose-only reference — both regressions
# that hide an issue's open PR and let the issue be selected twice.
_census_line="$(grep -F 'gh search prs --owner devantler-tech --archived=false --state open --limit 300 --json number,repository,title,author,isDraft,labels,updatedAt,url,body --jq' "${surveyor}" | head -1)"
[ -n "${_census_line}" ] || fail "step 1 no longer carries the PR-body census command (monorepo#3466)"
_census_filter="${_census_line#*--jq \'}"
_census_filter="${_census_filter%\'*}"
[ -n "${_census_filter}" ] && [ "${_census_filter}" != "${_census_line}" ] ||
  fail "could not extract the step-1 census jq filter (monorepo#3466)"
_census_fixture='[
  {"number":1,"repository":{"name":"platform"},"body":"Follow-up to platform#2451 and #2876; see devantler-tech/ksail#12.","closingIssuesReferences":[]},
  {"number":2,"repository":{"name":"platform"},"body":null},
  {"number":3,"repository":{"name":"platform"},"body":"no references here"}
]'
if ! _census_out="$(jq -c "${_census_filter}" <<<"${_census_fixture}" 2>&1)"; then
  fail "the step-1 census jq filter aborts on this fixture (a bodyless PR?): ${_census_out} (monorepo#3466)"
fi
[ "$(jq -c '.[0].refs' <<<"${_census_out}")" = '["#2451","#2876","devantler-tech/ksail#12"]' ] ||
  fail "the census does not extract prose references from a PR body: ${_census_out} (monorepo#3466)"
[ "$(jq -c '.[1].refs' <<<"${_census_out}")" = '[]' ] ||
  fail "a bodyless PR must census as refs=[] rather than abort: ${_census_out} (monorepo#3466)"
[ "$(jq -c '.[2].refs' <<<"${_census_out}")" = '[]' ] ||
  fail "a PR with no references must census as refs=[]: ${_census_out} (monorepo#3466)"
[ "$(jq -c '[.[]|has("body")]|any' <<<"${_census_out}")" = 'false' ] ||
  fail "the census must drop raw PR bodies from its output to keep the digest small (monorepo#3466)"
echo "portfolio surveyor contract: round-17 census execution assertions passed"

# ---------------------------------------------------------------------------------------------------
# Round 18 — EXECUTE the issue-aggregation reference predicate, not just its text (monorepo#3561).
# A row missing its `issueType` key used to be counted as untyped; it must fail closed as
# QUERY-UNKNOWN, while an explicit `issueType:null` still counts as untyped.
# ---------------------------------------------------------------------------------------------------
_agg_line="${_aggregation_shape% }"
unset _aggregation_shape
[[ "${_agg_line}" == *'nodes{number issueType{name}}'* ]] ||
  fail "cannot find the issue-aggregation reference command in the overlay (monorepo#3561)"
_agg_filter="${_agg_line#*jq -ce \'}"
_agg_filter="${_agg_filter%\'}"
[ "${_agg_filter}" != "${_agg_line}" ] || fail "cannot extract the jq program from the aggregation command (monorepo#3561)"
_agg_page() {
  printf '[{"data":{"repository":{"issues":{"totalCount":2,"nodes":[{"number":1,"issueType":{"name":"Bug"}},%s]}}}}]' "$1"
}
if ! _agg_out="$(_agg_page '{"number":2,"issueType":null}' | jq -ce "${_agg_filter}" 2>&1)"; then
  fail "an explicit issueType:null must count as untyped, not fail: ${_agg_out} (monorepo#3561)"
fi
[ "$(jq -c '.types' <<<"${_agg_out}")" = '[{"type":null,"count":1},{"type":"Bug","count":1}]' ] ||
  fail "the aggregation miscounts a complete answer: ${_agg_out} (monorepo#3561)"
for _agg_bad in '{"number":2}' '{"number":2,"issueType":"Bug"}' '{"number":2,"issueType":{"name":7}}'; do
  if _agg_out="$(_agg_page "${_agg_bad}" | jq -ce "${_agg_filter}" 2>&1)"; then
    fail "a malformed row ${_agg_bad} was counted instead of failing closed: ${_agg_out} (monorepo#3561)"
  fi
  grep -Fq 'QUERY-UNKNOWN' <<<"${_agg_out}" ||
    fail "a malformed row ${_agg_bad} failed without reporting QUERY-UNKNOWN: ${_agg_out} (monorepo#3561)"
done

# A non-object row aborts earlier, inside the uniqueness check, with jq's own error — still a failed
# (non-zero) read, never a count.
if _agg_out="$(_agg_page '2' | jq -ce "${_agg_filter}" 2>&1)"; then
  fail "a non-object row was counted instead of failing: ${_agg_out} (monorepo#3561)"
fi
echo "portfolio surveyor contract: round-18 aggregation execution assertions passed"

# ---------------------------------------------------------------------------------------------------
# Round 19 — the run loop dispatches the LOCAL surveyor overlay, and says so (monorepo#3526).
# monorepo#3180 decided that the unqualified `portfolio-surveyor` — this repository's
# .claude/agents/portfolio-surveyor.md — is the definition the survey loads until digest parity, and
# 28 of 29 measured dispatches already used it. Prose telling a run to spawn the plugin-qualified agent
# either names an agent some runtimes do not expose, or lets a run believe a plugin-only surveyor rule
# is live when it is not (#3179, #3223, #3338). The read-only guard keeps admitting both names; that
# is pinned by surveyor-hook-dispatch.test.sh and is deliberately not asserted here.
# ---------------------------------------------------------------------------------------------------
# Literal Markdown code spans; command substitution is intentionally disabled.
# shellcheck disable=SC2016
_survey_section="$(awk '/^## 1\. Survey/{inb=1} inb && /^## 2\./{exit} inb{print}' "${maintenance_skill}")"
[ -n "${_survey_section}" ] ||
  fail "cannot extract the '## 1. Survey' section of the run loop (monorepo#3526)"
_survey_dispatch="$(awk '/^\*\*Spawn the /{inb=1} inb{print} inb && /The surveyor:$/{exit}' <<<"${_survey_section}")"
[ -n "${_survey_dispatch}" ] ||
  fail "cannot extract the Survey step's dispatch paragraph ('**Spawn the …' up to 'The surveyor:') (monorepo#3526)"
_survey_dispatch="$(tr '\n' ' ' <<<"${_survey_dispatch}" | tr -s '[:space:]' ' ')"
# The dispatch paragraph is a few hundred words; a runaway extraction would scope the positive
# assertions to the whole section, where an unrelated sentence could satisfy them.
[ "$(wc -w <<<"${_survey_dispatch}" | tr -d ' ')" -lt 300 ] ||
  fail "the Survey dispatch paragraph extracted at runaway size — its 'The surveyor:' end anchor moved (monorepo#3526)"
grep -Fq "**Spawn the local \`portfolio-surveyor\` subagent** — \`subagent_type: portfolio-surveyor\`, unqualified" <<<"${_survey_dispatch}" ||
  fail "the Survey step does not dispatch the local, unqualified \`portfolio-surveyor\` (monorepo#3526)"
grep -Fq 'that file is the definition this run loop loads (monorepo#3180)' <<<"${_survey_dispatch}" ||
  fail "the Survey step does not name the local overlay as the loaded definition (monorepo#3526)"
grep -Fq "\`agentic-engineering:portfolio-surveyor\` is the **parity target**, not what runs" <<<"${_survey_dispatch}" ||
  fail "the Survey step does not name the plugin surveyor as the parity target (monorepo#3526)"
grep -Fq 'a rule that exists only upstream is not live until it is also in the local file' <<<"${_survey_dispatch}" ||
  fail "the Survey step does not say a plugin-only surveyor rule is not live (monorepo#3526)"
_survey_flat="$(tr '\n' ' ' <<<"${_survey_section}" | tr -s '[:space:]' ' ')"
for _stale in "from the installed \`agentic-engineering\` plugin" \
  'subagent_type: agentic-engineering:portfolio-surveyor' \
  'tell the plugin agent to read and follow the local'; do
  if grep -Fq -- "${_stale}" <<<"${_survey_flat}"; then
    fail "the Survey step still instructs the plugin-qualified dispatch (${_stale}) (monorepo#3526)"
  fi
done

# The contract sentence and the diff record must describe the same topology as the run loop.
# The contract sentence lives in the definition guide's section of the same name.
_contract_section="$(awk '/^## Agentic engineering plugin contract/{inb=1;print;next} inb && /^## /{exit} inb{print}' "${repo_root}/.claude/guides/definition-and-plugin.md")"
[ -n "${_contract_section}" ] ||
  fail "cannot extract the definition guide's '## Agentic engineering plugin contract' section (monorepo#3526)"
_contract_flat="$(tr '\n' ' ' <<<"${_contract_section}" | tr -s '[:space:]' ' ')"
grep -Fq "The run loop dispatches the local, unqualified \`portfolio-surveyor\` subagent" <<<"${_contract_flat}" ||
  fail "the plugin contract does not say the run loop dispatches the local surveyor (monorepo#3526)"
if grep -Fq "The run loop sources the \`portfolio-surveyor\` agent entry point from the plugin" <<<"${_contract_flat}"; then
  fail "the plugin contract still says the surveyor entry point is sourced from the plugin (monorepo#3526)"
fi
# The desired state pins the plugin surveyor's digest; saying which definition that digest covers is
# what stops a reader taking it as an integrity check on the overlay that actually runs.
grep -Fq "The desired state's \`portfolio-surveyor\` digest identifies that parity target, not the loaded overlay" <<<"${_contract_flat}" ||
  fail "the plugin contract does not say the desired-state surveyor digest covers the parity target, not the loaded overlay (monorepo#3526)"
if grep -Fq 'Until monorepo#3180 decides the topology' "${surveyor_diff}"; then
  fail "the surveyor diff record still treats the dispatch topology as undecided (monorepo#3526)"
fi
_diff_flat="$(tr '\n' ' ' <"${surveyor_diff}" | tr -s '[:space:]' ' ')"
grep -Fq 'monorepo#3180 decided the topology: the run loop dispatches this overlay until digest parity' <<<"${_diff_flat}" ||
  fail "the surveyor diff record does not record the decided topology (monorepo#3526)"
# The record's introduction is read first, so it must describe the same topology as its body.
grep -Fq 'The run loop **dispatches the local overlay**' <<<"${_diff_flat}" ||
  fail "the surveyor diff record's introduction does not say the run loop dispatches the local overlay (monorepo#3526)"
if grep -Fq 'The run loop **sources the agent entry point**' <<<"${_diff_flat}"; then
  fail "the surveyor diff record's introduction still says the entry point is sourced from the plugin (monorepo#3526)"
fi
echo "portfolio surveyor contract: round-19 dispatch-topology assertions passed"

# ── Round 20: local files are read with the Read/Grep/Glob tools, never through Bash ──
# Measured 2026-09-23..27 (monorepo#3638): 18 of 65 local surveyor dispatches spent a call on a Bash
# read of a local path (`jq`/`cat` on the instance registry step 2b tells them to resolve, or
# `ls <repo-root>/.claude/scripts | grep` to confirm a named helper exists), and every one was refused
# `a read must begin with a forge command`. The guard is right; the definition named the file but not
# the tool. The rule lives in the Safety block because that block is what the dispatched overlay
# carries. It is scoped to the delegated survey because the Codex inline survey reads this same
# overlay with no surveyor guard and no Read tool, so an unscoped rule would strand its registry read.
_local_read_rule_error() {
  local block="$1" rule clause
  grep -Fq 'Local files are read with the Read, Grep and Glob tools, never through Bash.' <<<"${block}" || {
    echo "the Safety block must say local files are read with the Read, Grep and Glob tools, never through Bash"
    return
  }
  rule=$(grep -A4 -F 'Local files are read with the Read, Grep and Glob tools' <<<"${block}" | tr '\n' ' ' | tr -s '[:space:]' ' ')
  for clause in 'In a delegated survey' 'the instance registry' 'whether a named helper exists' \
    'a read must begin with a forge command' 'An inline survey with no surveyor guard may read them with its shell.'; do
    grep -Fq "${clause}" <<<"${rule}" || {
      echo "the local-file read rule must name '${clause}'"
      return
    }
  done
}
_err=$(_local_read_rule_error "${_safety_block}")
[ -z "${_err}" ] || fail "portfolio-surveyor.md: ${_err} (#3638)"
# Negative controls: the same check must reject a block with the rule removed, and one with a single
# required clause removed, each for that specific reason. Without them a check that matched nothing
# would pass as silently as one that matched everything.
_mut_removed=$(grep -vF 'Local files are read with the Read, Grep and Glob tools' <<<"${_safety_block}")
[[ "$(_local_read_rule_error "${_mut_removed}")" == *'must say local files are read with the Read, Grep and Glob tools'* ]] ||
  fail "round-20 control: the local-read check did not reject a Safety block with the rule removed (#3638)"
_mut_scope=$(awk '{ sub(/In a delegated/, "In any"); print }' <<<"${_safety_block}")
[[ "$(_local_read_rule_error "${_mut_scope}")" == *"must name 'In a delegated survey'"* ]] ||
  fail "round-20 control: the local-read check did not reject a rule that lost its delegated-survey scope (#3638)"
_mut_inline=$(awk '{ sub(/may read them with its shell\./, "reads them the same way."); print }' <<<"${_safety_block}")
[[ "$(_local_read_rule_error "${_mut_inline}")" == *"must name 'An inline survey"* ]] ||
  fail "round-20 control: the local-read check did not reject a rule that dropped the inline-survey carve-out (#3638)"
echo "portfolio surveyor contract: round-20 local-file read assertions passed"

# ── monorepo#3067: the fifth active-work signal is a live process on this host ───────────────────
# Every other active-work signal is a published event, and #3053 read idle on all four (push 3h24m
# old) while two live sessions worked in its worktree. Pin the contract row and its discipline, and
# bind `holder=` to EVERY PR row template that carries `active=`: a document-wide match would stay
# green on the explanatory prose while one template silently dropped the field.
_holder_contract_error() {
  local flat="$1" clause
  for clause in \
    "A live process **outside your own session** working in a local checkout of its head branch, or a worktree a live session locked for a worker (\`holder=live:\`)" \
    "Never discount a \`live:\` just because it names your pid" \
    'A live process is a **current** fact, so it does not expire; it is re-read instead' \
    'immediately before your first push to a branch you did not create' \
    "\`self:\` is your own session and parks nothing" \
    "**\`unknown:\` is never \"no live holder\"**"; do
    case "${flat}" in
    *"${clause}"*) ;;
    *)
      echo "the active-work contract must say: ${clause}"
      return
      ;;
    esac
  done
}
_err=$(_holder_contract_error "${constitution_flat}")
[ -z "${_err}" ] || fail "${_err} (monorepo#3067)"
_mut=$(printf '%s' "${constitution_flat}" | sed 's/is never "no live holder"/is a pass/')
[[ "$(_holder_contract_error "${_mut}")" == *'never "no live holder"'* ]] ||
  fail "control: the holder contract check did not reject a contract that reads unknown as clear (monorepo#3067)"

for _clause in \
  '<repo-root>/.claude/scripts/pr-worktree-holder.sh --input -' \
  "**\`unknown\` is never \`none\`**" \
  'Run ONCE per survey (it reads the whole host, so never per PR)' \
  "a failed call or a missing line is \`unknown:query\`" \
  'every PR row carries the field' \
  "any PR with a live \`active=\` signal or \`holder=live:\` \`ACTIVELY-OWNED\`" \
  "Carries the same deepened pentad, \`active=\`, \`holder=\`, merge_group_result="; do
  case "${surveyor_flat}" in
  *"${_clause}"*) ;;
  *) fail "portfolio-surveyor.md must say: ${_clause} (monorepo#3067)" ;;
  esac
done

_holder_grammar='holder=<live:…|self:…|none|fork|unknown:<reason>>'
_holder_rows_error() {
  local file="$1" templates rows with
  # Join the indented continuations of each example before testing its emitted fields.
  templates=$(awk '
    /^- / { print row; row = $0; next }
    /^  / && row != "" { sub(/^ +/, ""); row = row " " $0; next }
    { print row; row = "" }
    END { print row }
  ' "${file}" | grep 'active=<.*merge_group_result=' || true)
  rows=$(printf '%s\n' "${templates}" | grep -c . || true)
  with=$(printf '%s\n' "${templates}" | grep -c -F "${_holder_grammar}" || true)
  if [ "${rows}" -lt 3 ]; then
    echo "found ${rows} PR row templates, so the holder= binding would be vacuous"
  elif [ "${rows}" != "${with}" ]; then
    echo "only ${with} of ${rows} PR row templates carry ${_holder_grammar}"
  fi
}
_err=$(_holder_rows_error "${surveyor}")
[ -z "${_err}" ] || fail "portfolio-surveyor.md: ${_err} (monorepo#3067)"
_holder_mutant="$(mktemp)"
awk -v g="${_holder_grammar}, " '
  !done && (i = index($0, g)) { $0 = substr($0, 1, i - 1) substr($0, i + length(g)); done = 1 }
  { print }' "${surveyor}" >"${_holder_mutant}"
_mut_err=$(_holder_rows_error "${_holder_mutant}")
rm -f "${_holder_mutant}"
[[ "${_mut_err}" == *'PR row templates carry'* ]] ||
  fail "control: the holder row binding did not reject a template that dropped holder= (monorepo#3067)"
echo "portfolio surveyor contract: monorepo#3067 worktree-holder assertions passed"

# ── monorepo#3506: an absent required gate is never reported as green ────────────────────────────
# The check rollup lists what ran, never what should have run, so a head that predates a required
# workflow read `checks=green` and could be classed ready. Pin the prescription, each mapping of
# the checker's `required=` value, and the grammar on every row template that carries `checks=`.
_required_gate_error() {
  local flat="$1" clause
  for clause in \
    "**(a) is \`green\` only when every REQUIRED gate ran at the head**" \
    "For each deepened PR with no ordinary failing check, run \`gh pr view <n> --repo devantler-tech/<repo> --json url,baseRefName,headRefOid | <repo-root>/.claude/scripts/required-gate-completeness.sh --input -\`" \
    "copy the value of its last line, \`required=\`, verbatim" \
    "\`complete\` leaves (a) as the rollup read it; any other value replaces \`green\`, or joins a \`managed-failing:\` one with \`+\`" \
    "A \`missing:<gate>\`, \`failing:<gate>\` or \`pending:<gate>\` PR is \`NEEDS-FIX\` naming the gate, **never \`REVIEW-READY\` or \`MERGE-READY\`**" \
    "\`pending:\` is still on its way, so its fix is to wait" \
    "\`unverified:<gate>\` (every readable gate passed, and this one has no readable surface) decides no class by itself" \
    "\`unknown:<reason>\`, a failed call or a missing \`required=\` line is \`QUERY-UNKNOWN … failed=checks:<reason>\`, **never \`green\`**" \
    "no ordinary failing check (\`managed-failing\` alone does not count), no missing, failing or pending required gate, it is not CONFLICTING"; do
    case "${flat}" in
    *"${clause}"*) ;;
    *)
      echo "portfolio-surveyor.md must say: ${clause}"
      return
      ;;
    esac
  done
}
_err=$(_required_gate_error "${surveyor_flat}")
[ -z "${_err}" ] || fail "${_err} (monorepo#3506)"
# Negative controls: each fail-open rewording must be rejected for its own clause, so a check that
# matched nothing could not pass as silently as one that matched everything.
_mut=$(printf '%s' "${surveyor_flat}" | sed "s/, \\*\\*never \`REVIEW-READY\` or \`MERGE-READY\`\\*\\*//")
[ "${_mut}" != "${surveyor_flat}" ] ||
  fail "control: the ready-class mutation changed nothing, so it proves nothing (monorepo#3506)"
[[ "$(_required_gate_error "${_mut}")" == *"PR is \`NEEDS-FIX\` naming the gate"* ]] ||
  fail "control: the required-gate check did not reject an overlay that lets a missing gate be ready (monorepo#3506)"
_mut=$(printf '%s' "${surveyor_flat}" | sed "s/; any other value replaces \`green\`, or joins/; any other value joins/")
[ "${_mut}" != "${surveyor_flat}" ] ||
  fail "control: the replaces-green mutation changed nothing, so it proves nothing (monorepo#3506)"
[[ "$(_required_gate_error "${_mut}")" == *"any other value replaces \`green\`"* ]] ||
  fail "control: the required-gate check did not reject an overlay that keeps green beside another value (monorepo#3506)"
_mut=$(printf '%s' "${surveyor_flat}" | sed "s/failed=checks:<reason>\`, \\*\\*never \`green\`\\*\\*/failed=checks:<reason>\`/")
[ "${_mut}" != "${surveyor_flat}" ] ||
  fail "control: the unknown mutation changed nothing, so it proves nothing (monorepo#3506)"
[[ "$(_required_gate_error "${_mut}")" == *"a missing \`required=\` line is"* ]] ||
  fail "control: the required-gate check did not reject an overlay that may read UNKNOWN as green (monorepo#3506)"
_mut=$(printf '%s' "${surveyor_flat}" | sed 's/, no missing, failing or pending required gate//')
[ "${_mut}" != "${surveyor_flat}" ] ||
  fail "control: the review-ready mutation changed nothing, so it proves nothing (monorepo#3506)"
[[ "$(_required_gate_error "${_mut}")" == *'no missing, failing or pending required gate'* ]] ||
  fail "control: the required-gate check did not reject a review-ready rule without the required-gate condition (monorepo#3506)"

_checks_grammar='checks=<green|<missing:X|failing:X|pending:X|unverified:X|managed-failing:X>[+…]>'
_checks_rows_error() {
  local file="$1" rows with
  rows=$(grep -c 'pentad: checks=<' "${file}" || true)
  with=$(grep 'pentad: checks=<' "${file}" | grep -c -F "pentad: ${_checks_grammar}," || true)
  if [ "${rows}" -lt 2 ]; then
    echo "found ${rows} row templates carrying checks=, so the grammar binding would be vacuous"
  elif [ "${rows}" != "${with}" ]; then
    echo "only ${with} of ${rows} row templates carry ${_checks_grammar}"
  fi
}
_err=$(_checks_rows_error "${surveyor}")
[ -z "${_err}" ] || fail "portfolio-surveyor.md: ${_err} (monorepo#3506)"
_checks_mutant="$(mktemp)"
awk '!done && sub(/missing:X\|failing:X\|pending:X\|unverified:X\|/, "failing:X|") { done = 1 } { print }' "${surveyor}" >"${_checks_mutant}"
_mut_err=$(_checks_rows_error "${_checks_mutant}")
rm -f "${_checks_mutant}"
[[ "${_mut_err}" == *'row templates carry'* ]] ||
  fail "control: the checks grammar binding did not reject a template that dropped the required-gate values (monorepo#3506)"
echo "portfolio surveyor contract: monorepo#3506 required-gate assertions passed"

# Native issue types select Advance work; a label is optional. A delivered Kata whose
# readback is not due must retain its date without appearing in the ready queue (#2264).
_advance_digest_error() {
  local text=$1
  if ! grep -Fq 'roadmap-ready → #<n> "<title>" (<type>)' <<<"${text}"; then
    echo 'Advance ready row must carry the native issue type'
  elif grep -Fq 'roadmap-ready → #<n> "<title>" (<label>)' <<<"${text}"; then
    echo 'Advance ready row must not require an issue label'
  elif ! grep -Fq 'future-dated measurement, date=<UTC date> (not yet actionable)' <<<"${text}"; then
    echo 'Advance must report a future measurement separately with its date'
  fi
}
_advance_digest=$(awk '
  /^### Advance$/ { inside = 1; next }
  inside && /^```$/ { ended = 1; exit }
  inside { print }
  END { if (!inside || !ended) exit 1 }
' "${surveyor}") || fail 'cannot extract the Advance digest schema (#2264)'
_err=$(_advance_digest_error "${_advance_digest}")
[ -z "${_err}" ] || fail "${_err} (#2264)"
_advance_old_type=${_advance_digest//(<type>)/(<label>)}
[[ "$(_advance_digest_error "${_advance_old_type}")" == *'native issue type'* ]] ||
  fail 'control: a label-only ready row was accepted (#2264)'
_advance_missing_date=${_advance_digest//date=<UTC date>/date=}
[[ "$(_advance_digest_error "${_advance_missing_date}")" == *'separately with its date'* ]] ||
  fail 'control: a future measurement without its date was accepted (#2264)'
_advance_duplicate_label="${_advance_digest}"$'\n''- <repo>: roadmap-ready → #<n> "<title>" (<label>)'
[[ "$(_advance_digest_error "${_advance_duplicate_label}")" == *'must not require an issue label'* ]] ||
  fail 'control: a second label-only ready row was accepted (#2264)'
echo 'portfolio surveyor contract: monorepo#2264 type-aware digest assertions passed'

# agent-plugins#599 / #2242: keep the deployed overlay aligned with the corrected
# canonical triage policy. These are definition-drift controls, not a model eval.
_triage_policy_error() {
  local text=$1 clause
  if grep -Fq 'label-less issues' <<<"${text}"; then
    echo 'optional label absence still establishes missing triage'
    return
  fi
  # shellcheck disable=SC2016 # These are literal Markdown contract clauses.
  for clause in \
    'Missing optional labels alone never establishes incomplete triage.' \
    'Where native issue types exist, use the untyped residual and other consumer-required metadata.' \
    'For PRs, judge missing metadata against the consuming contract; issue types do not classify PRs.' \
    'An incomplete read is `QUERY-UNKNOWN`, never evidence that required metadata is absent.'; do
    if ! grep -Fq -- "${clause}" <<<"${text}"; then
      printf 'missing triage obligation: %s\n' "${clause}"
      return
    fi
  done
}
_triage_policy=$(awk '
  /^5[.] \*\*Stale & contributor-facing[.]\*\*/ { inside=1 }
  inside && /^6[.] / { ended=1; exit }
  inside { print }
  END { if (!inside || !ended) exit 1 }
' "${surveyor}") || fail 'cannot extract operative triage policy (#2242)'
_err=$(_triage_policy_error "${_triage_policy}")
[ -z "${_err}" ] || fail "${_err} (#2242)"
if grep -Fq 'treat label-less issues as untriaged' "${surveyor}"; then
  fail 'issue enumeration still treats optional labels as required triage (#2242)'
fi
for _prefix in 'Missing optional labels alone' 'Where native issue types exist' \
  'For PRs, judge missing metadata' 'An incomplete read is'; do
  _mut=$(awk -v prefix="${_prefix}" '{ line=$0; sub(/^[[:space:]]+/,"",line); if (index(line,prefix)!=1) print }' <<<"${_triage_policy}")
  [ "${_mut}" != "${_triage_policy}" ] || fail 'triage removal control changed nothing (#2242)'
  [[ "$(_triage_policy_error "${_mut}")" == 'missing triage obligation:'* ]] ||
    fail 'a removed triage obligation was accepted (#2242)'
done
_mut="${_triage_policy}"$'\n''label-less issues/PRs (untriaged)'
[[ "$(_triage_policy_error "${_mut}")" == *'optional label absence'* ]] ||
  fail 'contradictory label-based triage was accepted (#2242)'
echo 'portfolio surveyor contract: native triage policy and five mutation controls passed'
test_run_completed=1
