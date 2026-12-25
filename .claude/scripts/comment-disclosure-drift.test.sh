#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/scripts/bugbot-request-marker.sh
# test-inputs: .claude/scripts/bugbot-request-marker.test.sh .claude/scripts/contract-text.sh
# test-inputs: .claude/scripts/disclosure-drift-sweep.sh
# test-inputs: .claude/scripts/disclosure-drift-sweep.test.sh .claude/scripts/go-helper-build.sh
# test-inputs: .claude/scripts/maintainer-comment-candidates.sh
# test-inputs: .claude/scripts/maintainer-comment-candidates.test.sh
# test-inputs: .claude/scripts/review-request-comment.sh
# test-inputs: .claude/scripts/review-request-comment.test.sh .github/workflows/ci.yaml AGENTS.md
#
# Contract test for comment-disclosure-drift.
#
# Two halves, because the guard has two:
#   1. the Go classifier's own suite (every defect shape, every false-positive guard)
#   2. the wrapper's contract — exit codes, usage validation, and above all that a
#      `gh` failure FAILS CLOSED instead of decoding to an empty comment set that
#      reports "no violations". A swallowed 5xx reading as clean is the exact
#      failure class this repository has been bitten by before.
set -Eeuo pipefail

# These original fixtures model the direct gh body interface. Keep that path
# covered; cmd/conditional-get tests the real wrapper with HTTP/cache fixtures.
export DISCLOSURE_API_CACHE_DIR=off

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
guard="$script_dir/comment-disclosure-drift.sh"
untrusted_input_guide="$script_dir/../guides/trust-and-input.md"
artifacts_guide="$script_dir/../guides/github-artifacts.md"

failures=0
tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/comment-disclosure-drift-test.XXXXXX")"
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
test_run_finished=0
# bash 3.2 can report a set -e abort inside an EXIT trap as exit 0, so require completion.
cleanup() {
  local status=$?
  rm -rf -- "$tmpdir"
  if [ "${test_run_finished}" != 1 ]; then
    echo "comment-disclosure-drift.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap cleanup EXIT

# expect_exit <want> <label> -- <command...>
expect_exit() {
  local want="$1" label="$2"
  shift 3 # drop want, label and the literal --
  local got=0
  "$@" >"$tmpdir/out" 2>"$tmpdir/err" || got=$?
  if [ "$got" != "$want" ]; then
    echo "FAIL  $label: exit $got, want $want"
    sed 's/^/        /' "$tmpdir/err" | head -5
    failures=$((failures + 1))
    return
  fi
  echo "ok    $label"
}

# expect_stdout <pattern> <label>  -- reads the last expect_exit's stdout
expect_stdout() {
  local pattern="$1" label="$2"
  if grep -qF -- "$pattern" "$tmpdir/out"; then
    echo "ok    $label"
  else
    echo "FAIL  $label: stdout did not contain: $pattern"
    sed 's/^/        /' "$tmpdir/out" | head -10
    failures=$((failures + 1))
  fi
}

# expect_stderr <pattern> <label>  -- reads the last expect_exit's stderr.
# An exit code alone cannot say WHICH rejection fired, and every usage error here
# shares exit 2; pinning the message is what stops an assertion passing for an
# unrelated reason.
expect_stderr() {
  local pattern="$1" label="$2"
  if grep -qF -- "$pattern" "$tmpdir/err"; then
    echo "ok    $label"
  else
    echo "FAIL  $label: stderr did not contain: $pattern"
    sed 's/^/        /' "$tmpdir/err" | head -10
    failures=$((failures + 1))
  fi
}

echo "== consumer contract: legacy review-request sender attribution =="
disambiguator="$({
  awk '
    /^\*\*Distinguish the human maintainer from yourself/ { in_section = 1 }
    in_section && /^\*\*Not every `claude\/\*` PR is yours/ { exit }
    in_section { print }
  ' "$untrusted_input_guide"
} | tr '\n' ' ' | tr -s '[:space:]' ' ')"
legacy_shape="\`> Requested by the 🤖 Daily AI Engineer\`"
permanent_rule='permanently own-output only when it begins the body'
human_holdout="the surrounding \`devantler\` comment remains a human-maintainer instruction"
if [[ "$disambiguator" == *"$legacy_shape"* ]] &&
  [[ "$disambiguator" == *"$permanent_rule"* ]] &&
  [[ "$disambiguator" == *"$human_holdout"* ]]; then
  echo "ok    legacy review-request sender attribution is pinned"
else
  echo "FAIL  legacy review-request sender attribution is not pinned in the disambiguator"
  failures=$((failures + 1))
fi

echo "== consumer contract: --since pairs Bugbot on full history, other lanes violate on sight =="
sweep_rule="$({
  awk '
    /^  🔴 \*\*On `--since`, read the findings/ { in_section = 1 }
    in_section && /^  It reports \*\*positive evidence of agent authorship only\*\*/ { exit }
    in_section { print }
  ' "$artifacts_guide"
} | tr '\n' ' ' | tr -s '[:space:]' ' ')"
# shellcheck disable=SC2016 # Markdown backticks are literal guide text.
reverify_scope='a bare `@cursor review` is **never paired on the sweep itself**'
# shellcheck disable=SC2016 # Markdown backticks are literal guide text.
non_bugbot_scope='A bare `@coderabbitai review` or `@codex review` is a violation on sight'
# shellcheck disable=SC2016 # Markdown backticks are literal guide text.
no_carveout_reason='`--issue` reports them violating even when a canonical disclosure comment sits immediately before them'
if [[ -n "$sweep_rule" ]] &&
  [[ "$sweep_rule" == *"$reverify_scope"* ]] &&
  [[ "$sweep_rule" == *"$non_bugbot_scope"* ]] &&
  [[ "$sweep_rule" == *"$no_carveout_reason"* ]]; then
  echo "ok    --since pairs the Bugbot body on full history, non-Bugbot triggers violate on sight"
else
  echo "FAIL  --since rule does not say the Bugbot body is paired on full history, not the sweep"
  failures=$((failures + 1))
fi

echo "== Go classifier suite =="
if (cd "$script_dir/comment-disclosure-drift-go" && go test -race -cover ./...); then
  echo "ok    go test"
else
  echo "FAIL  go test"
  failures=$((failures + 1))
fi

echo
echo "== wrapper: usage validation fails closed (exit 2) =="
expect_exit 2 "no arguments" -- bash "$guard"
expect_exit 2 "unknown flag" -- bash "$guard" --nope
expect_exit 2 "--repo without --issue" -- bash "$guard" --repo owner/repo
expect_exit 2 "--repo not owner/repo" -- bash "$guard" --repo notaslug --issue 1
expect_exit 2 "--issue not numeric" -- bash "$guard" --repo owner/repo --issue abc
expect_exit 2 "--issue negative" -- bash "$guard" --repo owner/repo --issue -3
expect_exit 2 "--input with --repo" -- bash "$guard" --input - --repo owner/repo --issue 1
expect_exit 2 "unreadable --input" -- bash "$guard" --input "$tmpdir/absent.json"
expect_exit 2 "--author without value" -- bash "$guard" --repo owner/repo --issue 1 --author

echo
echo "== wrapper: payload classification =="
# A compliant body and the bare-trigger carve-out: both must pass.
# The bare Bugbot trigger is exempt only when its disclosure comment IMMEDIATELY
# precedes it, so the pair is what must classify clean.
printf '%s' '[{"id":1,"user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\nrequesting a review"},
              {"id":2,"user":{"login":"devantler"},"body":"@cursor review"}]' >"$tmpdir/clean.json"
expect_exit 0 "clean payload exits 0" -- bash "$guard" --input "$tmpdir/clean.json"

# Each of the three defect shapes must exit 1 and name itself.
printf '%s' '[{"id":3,"html_url":"https://x/3","user":{"login":"devantler"},"body":"@coderabbitai full review\n\n> 🤖 Generated by the Agentic Engineer."}]' >"$tmpdir/trailing.json"
expect_exit 1 "appended disclosure after trigger exits 1" -- bash "$guard" --input "$tmpdir/trailing.json"
expect_stdout "undisclosed-trigger" "appended disclosure after trigger is named"

printf '%s' '[{"id":4,"html_url":"https://x/4","user":{"login":"devantler"},"body":"> Requested by the 🤖 Daily AI Engineer - CI is green"}]' >"$tmpdir/sender.json"
expect_exit 1 "sender marker exits 1" -- bash "$guard" --input "$tmpdir/sender.json"
expect_stdout "sender-marker" "sender marker is named"

# The same literal later in the body is a maintainer QUOTING the legacy artifact,
# not the comment's own sender identity. An anywhere-match would demote his control
# channel to agent output, the expensive direction of the asymmetric trust rule.
printf '%s' '[{"id":41,"user":{"login":"devantler"},"body":"Do not use this old marker again:\n\n> Requested by the 🤖 Daily AI Engineer - example"}]' >"$tmpdir/quoted-sender.json"
expect_exit 0 "mid-body legacy sender quote stays maintainer-authored" -- bash "$guard" --input "$tmpdir/quoted-sender.json"
expect_stdout "unattributable" "mid-body legacy sender quote is not agent evidence"

printf '%s' '[{"id":5,"html_url":"https://x/5","user":{"login":"devantler"},"body":"@coderabbitai review\n\nPlease review exact head abc"}]' >"$tmpdir/annotated.json"
expect_exit 1 "undisclosed trigger exits 1" -- bash "$guard" --input "$tmpdir/annotated.json"
expect_stdout "undisclosed-trigger" "undisclosed trigger is named"

# A DISCLOSED CodeRabbit trigger followed by prose is parsed as chat, so no review
# runs (monorepo#2942); the composed shape, with the trigger last, stays clean.
printf '%s' '[{"id":51,"html_url":"https://x/51","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\n@coderabbitai review\n\nAll 23 checks pass."}]' >"$tmpdir/extra-text.json"
expect_exit 1 "disclosed trigger with trailing prose exits 1" -- bash "$guard" --input "$tmpdir/extra-text.json"
expect_stdout "trigger-extra-text" "disclosed trigger with trailing prose is named"
printf '%s' '[{"id":52,"user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n<!-- review-request-head: 0123456789abcdef0123456789abcdef01234567 provider=cr -->\n\n@coderabbitai review"}]' >"$tmpdir/composed.json"
expect_exit 0 "composed CodeRabbit request is clean" -- bash "$guard" --input "$tmpdir/composed.json"

# The maintainer's own prose carries no robot marker. Flagging it would turn his
# control channel into a defect report -- the dangerous direction.
printf '%s' '[{"id":6,"user":{"login":"devantler"},"body":"Drop the human promotion gate. I always approve your work anyhow."}]' >"$tmpdir/maintainer.json"
expect_exit 0 "maintainer prose is not a violation" -- bash "$guard" --input "$tmpdir/maintainer.json"
expect_stdout "unattributable" "unattributable residual is disclosed on a clean run"

# A four-space-indented first line renders as a Markdown CODE BLOCK, so it SHOWS a
# trigger rather than issuing one. That is how the maintainer writes an example, and
# trimming the indentation made his comment byte-identical to an agent's trigger --
# flagging the control channel, the one direction this guard must never fail in.
printf '%s' '[{"id":20,"user":{"login":"devantler"},"body":"    @codex review\n\nThat is the trigger to use next time."}]' >"$tmpdir/indented-trigger.json"
expect_exit 0 "an indented trigger example is not agent evidence" -- bash "$guard" --input "$tmpdir/indented-trigger.json"

# A leading TAB is the other CommonMark code-block form.
printf '%s' '[{"id":21,"user":{"login":"devantler"},"body":"\t> Requested by the 🤖 Daily AI Engineer - example"}]' >"$tmpdir/indented-sender.json"
expect_exit 0 "a tab-indented sender marker is not agent evidence" -- bash "$guard" --input "$tmpdir/indented-sender.json"

# ...and the true positive is PRESERVED: one to three spaces is ordinary text in
# CommonMark, not a code block, so a slightly-indented real trigger still counts.
printf '%s' '[{"id":22,"html_url":"https://x/22","user":{"login":"devantler"},"body":"   @codex review\n\nhead abc"}]' >"$tmpdir/slight-indent.json"
expect_exit 1 "a 3-space indented trigger is still a violation" -- bash "$guard" --input "$tmpdir/slight-indent.json"
expect_stdout "undisclosed-trigger" "3-space indented trigger is named"

# An empty --author matches no record at all, so the guard would classify nothing and
# still exit 0 with "all 0 comments satisfy" -- a clean sweep over an unchecked corpus.
printf '%s' '[{"id":30,"html_url":"https://x/30","user":{"login":"devantler"},"body":"@codex review\n\nhead abc"}]' >"$tmpdir/emptyauthor.json"
expect_exit 2 "an empty --author fails closed, never a clean sweep" -- bash "$guard" --input "$tmpdir/emptyauthor.json" --author ""

# Another author's comment is never the agent's problem.
printf '%s' '[{"id":7,"user":{"login":"coderabbitai"},"body":"@coderabbitai review\n\nextra"}]' >"$tmpdir/otherauthor.json"
expect_exit 0 "other authors are skipped" -- bash "$guard" --input "$tmpdir/otherauthor.json"

echo
echo "== wrapper: unparseable payload fails closed, never 'clean' =="
printf 'not json at all' >"$tmpdir/garbage.json"
expect_exit 2 "garbage payload exits 2" -- bash "$guard" --input "$tmpdir/garbage.json"
: >"$tmpdir/empty.json"
expect_exit 2 "empty payload exits 2" -- bash "$guard" --input "$tmpdir/empty.json"

echo
echo "== wrapper: a gh failure fails closed =="
# Stub gh on PATH so the failure path is exercised without network access.
stubdir="$tmpdir/stub"
mkdir -p "$stubdir"
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
echo "HTTP 502: 502 Bad Gateway" >&2
exit 1
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "gh non-zero exits 2 (not 0)" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1

# A gh that succeeds but returns nothing must also fail closed: an empty payload
# would otherwise classify zero comments and report no violations.
#
# Measured: this assertion still passes with the wrapper's own `-s` check removed,
# because the Go guard's decode rejects an empty payload too. The two are
# deliberate defence-in-depth and the assertion pins the BEHAVIOUR; it does not
# discriminate which layer enforces it.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "gh empty-but-successful exits 2" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1

# Codex P1 (#2720): gh --paginate emits ONE ARRAY PER PAGE. A multi-page response
# must be flattened, not handed to the guard as concatenated arrays (which exits 2
# and silently stops checking the busiest discussions).
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[{"id":1,"html_url":"https://x/1","user":{"login":"devantler"},"body":"> \ud83e\udd16 Generated by the Agentic Engineer\n\npage one"}]'
printf '%s' '[{"id":2,"html_url":"https://x/2","user":{"login":"devantler"},"body":"@codex review\n\npage two extra content"}]'
STUB
chmod +x "$stubdir/gh"
expect_exit 1 "multi-page response is flattened and classified" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1
expect_stdout "undisclosed-trigger" "violation on page TWO is found"

# CodeRabbit 🟠 (#2720): an issue with NO comments is legitimate. A valid `[]`
# must exit 0 (nothing to check), not 2 -- gh's raw output is already checked for
# byte-emptiness above, so a real `[]` is distinguishable from "gh produced nothing".
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[]'
STUB
chmod +x "$stubdir/gh"
expect_exit 0 "valid empty comment list exits 0" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1

# CodeRabbit 🟠 (#2720): a record with no identifiable author previously passed the
# shape check and was then SKIPPED by the classifier as a non-matching author --
# a comment silently not checked, reported as clean. It must fail closed instead.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[{"id":1,"body":"@codex review\n\nextra","user":{}}]'
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "author-less record fails closed" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1

# A deleted account comes back as an explicit `"user": null` (monorepo#5184). It is
# attributed to `ghost`, so the repository still gets a verdict, while a record with
# no `user` key at all keeps failing closed.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[{"id":1,"body":"@codex review\n\nextra","user":null}]'
STUB
chmod +x "$stubdir/gh"
expect_exit 0 "deleted-account record is attributed to ghost" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[{"id":1,"body":"@codex review\n\nextra"}]'
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "record without a user key fails closed" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1
expect_stderr "is not an array of author-attributed comments" "record without a user key fails on the author check"

# The `author` string shape is an equally valid attribution.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[{"id":1,"body":"plain maintainer prose","author":"devantler"}]'
STUB
chmod +x "$stubdir/gh"
expect_exit 0 "author-string shape is accepted" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1

# A GitHub error object must not survive as a clean sweep.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '{"message":"Not Found","documentation_url":"https://docs.github.com"}'
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "gh error object exits 2, never clean" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1

# And the success path through gh must still classify.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[{"id":9,"html_url":"https://x/9","user":{"login":"devantler"},"body":"@codex review\n\nextra content"}]'
STUB
chmod +x "$stubdir/gh"
expect_exit 1 "gh success path classifies" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1
expect_stdout "undisclosed-trigger" "gh success path names the shape"

echo
echo "== wrapper: --since sweeps the REPO, so regression is visible rather than found by chance =="
# Without a repo-wide mode the check can only be aimed at an issue number somebody
# already suspects -- which is how #2609's 18 offending comments accumulated across
# four issues nobody thought to point it at.

expect_exit 2 "--since without a value" -- bash "$guard" --repo owner/repo --since
expect_exit 2 "--since needs --repo" -- bash "$guard" --since 2026-08-10T00:00:00Z
expect_exit 2 "--since with --input" -- bash "$guard" --input - --since 2026-08-10T00:00:00Z
# Scope must be unambiguous: one issue OR the repo, never a silent preference.
expect_exit 2 "--since with --issue is ambiguous" -- bash "$guard" --repo owner/repo --issue 1 --since 2026-08-10T00:00:00Z
# A malformed timestamp is rejected locally so the caller reads a plain message
# rather than a 422, and so an obvious typo costs no network call. Measured
# 2026-08-11: GitHub answers an unparseable `since` with HTTP 422 -- it does NOT
# silently widen the window -- so this is defence in depth and a better error, not
# the only thing between a typo and a falsely-clean sweep.
#
# These two MUST run against a gh that would otherwise SUCCEED. Measured while
# ablating: without a stub, `owner/repo` does not exist, so real gh fails and the
# assertion passes on exit 2 whether or not the local validation exists at all --
# it pinned the fake repo, not the check. With a stub that returns a clean `[]`,
# exit 2 can only come from the local shape check, and the stderr assertion names
# which rejection fired.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$ARGLOG"
printf '%s' '[]'
STUB
chmod +x "$stubdir/gh"
: >"$tmpdir/args"
expect_exit 2 "--since rejects a non-timestamp" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since yesterday
expect_stderr "ISO-8601" "non-timestamp is rejected by the local shape check"
expect_exit 2 "--since rejects a date without a time" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since 2026-08-10
expect_stderr "ISO-8601" "date-without-time is rejected by the local shape check"
# The check must run BEFORE the network call -- "no call spent on an obvious typo"
# is one of its two stated justifications, and exit codes alone cannot show it. A
# regression that validated after fetching would still exit 2 here.
if [ ! -s "$tmpdir/args" ]; then
  echo "ok    a malformed --since spends no gh call"
else
  echo "FAIL  a malformed --since invoked gh; args were:"
  sed 's/^/        /' "$tmpdir/args"
  failures=$((failures + 1))
fi
# Positive control: the SAME stub, with a well-formed timestamp, must reach the
# classifier and exit 0 -- otherwise the two assertions above could be passing
# because the stub itself is broken. This one MUST invoke gh, which also proves
# the emptiness check above measured a real difference and not a broken ARGLOG.
: >"$tmpdir/args"
expect_exit 0 "a well-formed --since reaches the classifier through the same stub" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
if [ -s "$tmpdir/args" ]; then
  echo "ok    a well-formed --since does invoke gh"
else
  echo "FAIL  a well-formed --since never invoked gh, so the no-call assertion above proves nothing"
  failures=$((failures + 1))
fi

# The glob is a shape check, not a validity check: a shape-valid but impossible
# instant passes it and reaches GitHub, which answers 422 (measured 2026-08-11).
# That must fail closed on the gh-error path rather than reading as a clean sweep --
# the other half of what the corrected comment in the wrapper claims.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$ARGLOG"
echo 'gh: The since parameter needs to be in ISO 8601 format: YYYY-MM-DDTHH:MM:SSZ (HTTP 422)' >&2
exit 1
STUB
chmod +x "$stubdir/gh"
: >"$tmpdir/args"
expect_exit 2 "a shape-valid impossible instant fails closed on the 422" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since 2026-19-39T29:59:69Z
if [ -s "$tmpdir/args" ]; then
  echo "ok    the impossible instant passed the glob and reached gh"
else
  echo "FAIL  the impossible instant was rejected locally, so this fixture no longer covers the 422 path"
  failures=$((failures + 1))
fi

# THE load-bearing assertion: --since must hit the repo-wide comments endpoint.
# A sweep that silently read one issue would classify a handful of comments and
# report the whole repo clean.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$ARGLOG"
case "$*" in *"/pulls"*) printf '%s' '[]'; exit 0 ;; esac # the review surfaces are quiet here
printf '%s' '[{"id":40,"html_url":"https://x/40","issue_url":"https://api.github.com/repos/o/r/issues/1","user":{"login":"devantler"},"body":"@codex review\n\nhead abc"}]'
STUB
chmod +x "$stubdir/gh"
: >"$tmpdir/args"
expect_exit 1 "--since classifies and finds the violation" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stdout "undisclosed-trigger" "--since names the shape"
if grep -qF 'repos/owner/repo/issues/comments' "$tmpdir/args" &&
  grep -qF 'since=2026-08-10T00:00:00Z' "$tmpdir/args" &&
  ! grep -qE 'repos/owner/repo/issues/[0-9]+/comments' "$tmpdir/args"; then
  echo "ok    --since queries the repo-wide endpoint with the timestamp"
else
  echo "FAIL  --since did not query the repo-wide endpoint; gh args were:"
  sed 's/^/        /' "$tmpdir/args"
  failures=$((failures + 1))
fi
# The classifier needs each discussion oldest-first. The endpoint already returns
# ascending created order, but an implicit default is not a contract, so the order
# is requested explicitly -- and that request is what this pins.
if grep -qF 'sort=created' "$tmpdir/args" && grep -qF 'direction=asc' "$tmpdir/args"; then
  echo "ok    --since pins the sort order rather than inheriting a default"
else
  echo "FAIL  --since did not pin sort/direction; gh args were:"
  sed 's/^/        /' "$tmpdir/args"
  failures=$((failures + 1))
fi

# On the repo-wide path a record without issue_url is not a discussion legitimately
# lacking one -- it collapses every discussion into the empty key and re-opens the
# cross-discussion carve-out this mode was fixed for. It must fail closed rather
# than classify. (--input keeps issue_url optional; that is the single-discussion
# case, asserted by the payload-classification section above.)
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[{"id":50,"html_url":"https://x/50","issue_url":"https://api.github.com/repos/o/r/issues/1","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\ndisclosed"},
              {"id":51,"html_url":"https://x/51","user":{"login":"devantler"},"body":"@cursor review"}]'
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "--since fails closed when a record has no issue_url" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stderr "issue_url" "the missing discussion key is named"

# A sweep never pairs a bare trigger on the payload. `since` selects by UPDATED time,
# so a discussion's history is non-contiguous: a disclosure just before the window is
# missing, and an edited old disclosure can sit next to a new trigger while the comment
# that really precedes it is absent. The wrapper fetches each such discussion in full
# and the trigger is paired there (monorepo#2781). The stub answers the sweep endpoint
# and the per-issue endpoint separately, so each case controls both views.
sweep_stub() { # <sweep-json> <issue-1-history-json>
  cat >"$stubdir/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"\${ARGLOG:-/dev/null}"
case "\$*" in
  *"issues/comments?since="*) printf '%s' '$1' ;;
  *"repos/owner/repo/issues/1/comments"*) printf '%s' '$2' ;;
  *"/pulls"*) printf '%s' '[]' ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$stubdir/gh"
}
disclosure_60='{"id":60,"html_url":"https://x/60","issue_url":"https://api.github.com/repos/o/r/issues/1","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\nrequesting"}'
prose_61='{"id":61,"html_url":"https://x/61","issue_url":"https://api.github.com/repos/o/r/issues/1","user":{"login":"devantler"},"body":"the build is green"}'
trigger_62='{"id":62,"html_url":"https://x/62","issue_url":"https://api.github.com/repos/o/r/issues/1","user":{"login":"devantler"},"body":"@cursor review"}'

# Acceptance 1: the disclosure falls before the window, so only the trigger is swept.
sweep_stub "[$trigger_62]" "[$disclosure_60,$trigger_62]"
: >"$tmpdir/args"
expect_exit 0 "a sweep pairs a boundary trigger with the disclosure before its window" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
if grep -qF 'repos/owner/repo/issues/1/comments' "$tmpdir/args"; then
  echo "ok    the sweep fetched the flagged discussion's full history"
else
  echo "FAIL  the sweep never fetched the flagged discussion; gh args were:"
  sed 's/^/        /' "$tmpdir/args"
  failures=$((failures + 1))
fi

# The fail-open shape: an edited old disclosure LOOKS adjacent in the sweep, but the
# history has an undisclosed agent comment between it and the trigger.
sweep_stub "[$disclosure_60,$trigger_62]" "[$disclosure_60,$prose_61,$trigger_62]"
expect_exit 1 "a sweep does not pair on an adjacency the history contradicts" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stdout "undisclosed-trigger" "the falsely adjacent trigger is named"

# Acceptance 2: a genuinely unpaired trigger is still reported.
sweep_stub "[$trigger_62]" "[$trigger_62]"
expect_exit 1 "a sweep still reports a trigger with no disclosure before it" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stdout "undisclosed-trigger" "the unpaired sweep trigger is named"

# A trigger deleted between the sweep and the history read leaves the history without
# it, so its predecessor cannot be checked: UNKNOWN, never a violation or a pairing.
sweep_stub "[$trigger_62]" "[]"
expect_exit 2 "a sweep exits 2 when a swept trigger is missing from its history" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stderr "missing from" "the unverifiable trigger is named"

# The history read fails closed: an unread discussion is UNKNOWN, never a pairing.
cat >"$stubdir/gh" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *"issues/comments?since="*) printf '%s' '[$trigger_62]' ;;
  *) echo 'gh: Server Error (HTTP 502)' >&2; exit 1 ;;
esac
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "a sweep exits 2 when a flagged discussion's history cannot be read" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z

# A history record without its discussion cannot be paired, so it fails closed too.
sweep_stub "[$trigger_62]" '[{"id":60,"html_url":"https://x/60","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\nrequesting"},{"id":62,"html_url":"https://x/62","user":{"login":"devantler"},"body":"@cursor review"}]'
expect_exit 2 "a sweep exits 2 when the history names no discussion" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z

printf '%s' '[{"id":60,"issue_url":"https://api.github.com/repos/o/r/issues/1","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\nrequesting"},
              {"id":61,"issue_url":"https://api.github.com/repos/o/r/issues/1","user":{"login":"devantler"},"body":"@cursor review"}]' >"$tmpdir/pair.json"
expect_exit 0 "the same pair via --input keeps its carve-out" -- bash "$guard" --input "$tmpdir/pair.json"

# The fail-closed properties must hold on this path too -- they are per-endpoint,
# not per-flag, and a sweep that reads clean on a 502 is worse than no sweep.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
echo "HTTP 502: 502 Bad Gateway" >&2
exit 1
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "--since fails closed on a gh error" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z

cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '{"message":"Not Found","documentation_url":"https://docs.github.com"}'
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "--since fails closed on an error object" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z

# Multi-page is the NORMAL case repo-wide (176 comments over ~2 days, measured), so
# the flatten must apply here or the busiest windows are exactly the unchecked ones.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in *"/pulls"*) printf '%s' '[]'; exit 0 ;; esac # the review surfaces are quiet here
printf '%s' '[{"id":41,"html_url":"https://x/41","issue_url":"https://api.github.com/repos/o/r/issues/1","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\npage one"}]'
printf '%s' '[{"id":42,"html_url":"https://x/42","issue_url":"https://api.github.com/repos/o/r/issues/2","user":{"login":"devantler"},"body":"> Requested by the 🤖 Daily AI Engineer - page two"}]'
STUB
chmod +x "$stubdir/gh"
expect_exit 1 "--since flattens multiple pages" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stdout "sender-marker" "--since finds a violation on page TWO"

# A quiet window is legitimately clean and must exit 0, not 2.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[]'
STUB
chmod +x "$stubdir/gh"
expect_exit 0 "--since on a quiet window exits 0" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z

echo
echo "== wrapper: --pr also sweeps review bodies (monorepo#3457) =="
# The stub answers by endpoint: a clean conversation, and a review list holding one
# undisclosed sha-bound verdict, one disclosed review and one EMPTY container review.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  */pulls/1/reviews)
    printf '%s' '[{"id":51,"html_url":"https://x/r51","user":{"login":"devantler"},"body":"Exact-head review for ea434aa4ebcaa144cac01e74212f41e161940907 (non-Copilot): no findings."},{"id":52,"html_url":"https://x/r52","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\nno findings"},{"id":53,"html_url":"https://x/r53","user":{"login":"devantler"},"body":""}]'
    ;;
  */pulls/1/comments)
    printf '%s' '[]'
    ;;
  */issues/1/comments)
    printf '%s' '[{"id":50,"html_url":"https://x/50","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\nclean"}]'
    ;;
  *)
    echo "unexpected endpoint: $2" >&2
    exit 1
    ;;
esac
STUB
chmod +x "$stubdir/gh"
expect_exit 1 "--pr reports an undisclosed review verdict" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --pr 1
expect_stdout "undisclosed-review-verdict https://x/r51" "the violation names the review"
expect_stdout "1 of 2 devantler comment(s) fail" "the empty container review is dropped, not counted"
# The control: --issue reads the conversation only, which is clean here.
expect_exit 0 "--issue does not read review bodies" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1

# A failed reviews read must fail closed, never report the clean conversation alone.
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  */pulls/1/reviews) echo "HTTP 502: 502 Bad Gateway" >&2; exit 1 ;;
  *) printf '%s' '[]' ;;
esac
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "--pr fails closed when the reviews read fails" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --pr 1

echo
echo "== wrapper: --pr also sweeps inline review comments (monorepo#3044) =="
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  */pulls/1/comments)
    printf '%s' '[{"id":81,"html_url":"https://x/pull/1#discussion_r81","pull_request_url":"https://api.github.com/repos/o/r/pulls/1","user":{"login":"devantler"},"body":"@coderabbitai review\n\nplease look again"}]'
    ;;
  *) printf '%s' '[]' ;;
esac
STUB
chmod +x "$stubdir/gh"
expect_exit 1 "--pr reports an undisclosed inline review comment" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --pr 1
expect_stdout "https://x/pull/1#discussion_r81" "the violation names the inline comment"
expect_exit 0 "--issue does not read inline review comments" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --issue 1

cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  */pulls/1/comments) echo "HTTP 502: 502 Bad Gateway" >&2; exit 1 ;;
  *) printf '%s' '[]' ;;
esac
STUB
chmod +x "$stubdir/gh"
expect_exit 2 "--pr fails closed when the inline read fails" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --pr 1

echo
echo "== wrapper: --since sweeps review bodies and inline comments too (monorepo#3044) =="
# The stub routes by endpoint. Pull request 7 was updated inside the window and 8
# before it, so 8's reviews must never be read: its stub fails, which would exit 2.
since_review_stub() { # <pulls-page-json> <pr-7-reviews-json> <inline-json>
  cat >"$stubdir/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"\${ARGLOG:-/dev/null}"
case "\$2" in
  *"/issues/comments?since="*) printf '%s' '[]' ;;
  *"/pulls/comments?since="*) printf '%s' '$3' ;;
  *"/pulls?state=all"*) printf '%s' '$1' ;;
  *"/pulls/7/reviews") printf '%s' '$2' ;;
  *) echo "unexpected endpoint: \$2" >&2; exit 1 ;;
esac
STUB
  chmod +x "$stubdir/gh"
}
pr_7='{"number":7,"updated_at":"2026-08-10T05:00:00Z"}'
pr_8='{"number":8,"updated_at":"2026-08-09T23:00:00Z"}'
review_in_window='{"id":71,"html_url":"https://x/pull/7#pullrequestreview-71","submitted_at":"2026-08-10T04:00:00Z","user":{"login":"devantler"},"body":"Exact-head review for ea434aa4ebcaa144cac01e74212f41e161940907 (non-Copilot): no findings."}'
review_before_window='{"id":70,"html_url":"https://x/pull/7#pullrequestreview-70","submitted_at":"2026-08-09T22:00:00Z","user":{"login":"devantler"},"body":"Exact-head review for 1111111111111111111111111111111111111111 (non-Copilot): no findings."}'
review_container='{"id":72,"html_url":"https://x/pull/7#pullrequestreview-72","submitted_at":"2026-08-10T04:30:00Z","user":{"login":"devantler"},"body":""}'

since_review_stub "[$pr_7,$pr_8]" "[$review_before_window,$review_in_window,$review_container]" '[]'
: >"$tmpdir/args"
expect_exit 1 "--since reports an undisclosed review body in the window" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stdout "https://x/pull/7#pullrequestreview-71" "the in-window review is named"
expect_stdout "1 of 1 devantler comment(s) fail" "the pre-window review and the empty container are not classified"
if grep -qF 'repos/owner/repo/pulls?state=all&sort=updated&direction=desc' "$tmpdir/args" &&
  ! grep -qF 'pulls/8/reviews' "$tmpdir/args"; then
  echo "ok    --since lists pull requests by update time and skips those outside the window"
else
  echo "FAIL  --since did not list pull requests newest-first, or read one outside the window; gh args were:"
  sed 's/^/        /' "$tmpdir/args"
  failures=$((failures + 1))
fi

# Control: the same window with only a disclosed review is clean.
since_review_stub "[$pr_7]" '[{"id":73,"html_url":"https://x/pull/7#pullrequestreview-73","submitted_at":"2026-08-10T04:00:00Z","user":{"login":"devantler"},"body":"> 🤖 Generated by the Agentic Engineer\n\nno findings"}]' '[]'
expect_exit 0 "--since is clean when the window's reviews are disclosed" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z

since_review_stub '[]' '[]' '[{"id":82,"html_url":"https://x/pull/7#discussion_r82","pull_request_url":"https://api.github.com/repos/o/r/pulls/7","user":{"login":"devantler"},"body":"@codex review\n\nagain"}]'
: >"$tmpdir/args"
expect_exit 1 "--since reports an undisclosed inline review comment" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stdout "https://x/pull/7#discussion_r82" "the inline comment is named"
if grep -qF 'repos/owner/repo/pulls/comments?since=2026-08-10T00:00:00Z' "$tmpdir/args"; then
  echo "ok    --since reads inline comments from the repo-wide endpoint with the timestamp"
else
  echo "FAIL  --since did not read the repo-wide inline endpoint; gh args were:"
  sed 's/^/        /' "$tmpdir/args"
  failures=$((failures + 1))
fi

# A full page whose oldest pull request is still inside the window means more may
# follow, so the listing must read the next page — and stop once a page reaches past it.
full_page="$(jq -cn '[range(100) | {number: (1000 + .), updated_at: "2026-08-10T06:00:00Z"}]')"
cat >"$stubdir/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"\$ARGLOG"
case "\$2" in
  *"/pulls?state=all"*"&page=1") printf '%s' '$full_page' ;;
  *"/pulls?state=all"*"&page=2") printf '%s' '[$pr_7,$pr_8]' ;;
  *"/pulls/7/reviews") printf '%s' '[$review_in_window]' ;;
  *) printf '%s' '[]' ;;
esac
STUB
chmod +x "$stubdir/gh"
: >"$tmpdir/args"
expect_exit 1 "--since follows the listing onto a second page" -- env PATH="$stubdir:$PATH" ARGLOG="$tmpdir/args" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stdout "https://x/pull/7#pullrequestreview-71" "a review on the second page is found"
if grep -qF '&page=2' "$tmpdir/args" && ! grep -qF '&page=3' "$tmpdir/args"; then
  echo "ok    the listing reads page 2 and stops at the page that reaches past the window"
else
  echo "FAIL  the listing did not stop where the window ends; gh args were:"
  grep -F 'state=all' "$tmpdir/args" | sed 's/^/        /'
  failures=$((failures + 1))
fi

# Every new read fails closed: a failed or malformed one is UNKNOWN, never clean.
since_review_stub "[$pr_7]" "[$review_in_window]" '[]'
sed -i.bak 's#\*"/pulls?state=all"\*) printf .*#*"/pulls?state=all"*) echo "HTTP 502" >\&2; exit 1 ;;#' "$stubdir/gh"
expect_exit 2 "--since fails closed when the pull request listing fails" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
since_review_stub '[{"number":7}]' "[$review_in_window]" '[]'
expect_exit 2 "--since fails closed on a listed pull request without an update time" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
expect_stderr "not an array of pull requests" "the malformed listing is named"
since_review_stub "[$pr_7]" "[$review_in_window]" '[]'
sed -i.bak 's#\*"/pulls/7/reviews") printf .*#*"/pulls/7/reviews") echo "HTTP 502" >\&2; exit 1 ;;#' "$stubdir/gh"
expect_exit 2 "--since fails closed when a pull request's reviews cannot be read" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z
since_review_stub '[]' '[]' '[]'
sed -i.bak 's#\*"/pulls/comments?since="\*) printf .*#*"/pulls/comments?since="*) echo "HTTP 502" >\&2; exit 1 ;;#' "$stubdir/gh"
expect_exit 2 "--since fails closed when the inline comments read fails" -- env PATH="$stubdir:$PATH" bash "$guard" --repo owner/repo --since 2026-08-10T00:00:00Z

echo
test_run_finished=1
if [ "$failures" -ne 0 ]; then
  echo "comment-disclosure-drift.test.sh: $failures assertion(s) failed"
  exit 1
fi
echo "comment-disclosure-drift.test.sh: all assertions passed"
