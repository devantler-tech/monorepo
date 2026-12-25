#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/guides/cadence.md .claude/scripts/board-archive.sh
# test-inputs: .claude/scripts/board-archive.test.sh .claude/scripts/claude-task-live-runs.sh
# test-inputs: .claude/scripts/claude-task-live-runs.test.sh .claude/scripts/disk-preflight.sh
# test-inputs: .claude/scripts/disk-preflight.test.sh .claude/scripts/graphql-availability.sh
# test-inputs: .claude/scripts/graphql-availability.test.sh .github/workflows/ci.yaml AGENTS.md
# RED/GREEN coverage for review-lane-health.sh: each verdict from recorded events, the artifact
# classification against a stub gh, and a failed read reported as UNKNOWN.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
checker="$root/.claude/scripts/review-lane-health.sh"
tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "review-lane-health.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT
fail() {
  echo "review-lane-health test: $*" >&2
  exit 1
}

now=1790000000 # 2026-09-21T14:13:20Z
# Every run names a cache directory inside $tmp and leaves the sweep cache off, so no case reads the
# real per-user cache or another case's sweep; the cache cases below switch it on. $at overrides the
# clock.
run() {
  set +e
  "$checker" --cache-dir "$tmp/cache" --cache-seconds 0 "$@" --now "${at:-$now}" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
}
expect() { # <label> <rc> <line fragment>
  [ "$rc" -eq "$2" ] || {
    cat "$tmp/out" "$tmp/err" >&2
    fail "$1: rc=$rc, want $2"
  }
  grep -qF -- "$3" "$tmp/out" || {
    cat "$tmp/out" >&2
    fail "$1: missing '$3'"
  }
}
events() {
  printf '%b' "$1" >"$tmp/events"
  run --events "$tmp/events"
}

events 'cr\t2026-09-21T10:00:00Z\tfail\trate-limit\ncr\t2026-09-21T11:00:00Z\tok\t-\n'
expect "review after a refusal" 0 "cr=OK last-review 2026-09-21T11:00:00Z"
grep -qF "codex=NO-EVIDENCE" "$tmp/out" || fail "a lane without artifacts must be NO-EVIDENCE"

events 'codex\t2026-09-21T09:00:00Z\tok\t-\ncodex\t2026-09-21T10:00:00Z\tfail\tusage-limit\n'
expect "usage limit" 1 "codex=DOWN usage-limit since 2026-09-21T10:00:00Z last-review 2026-09-21T09:00:00Z — MAINTAINER-ONLY"

events 'cr\t2026-09-21T12:00:00Z\tok\t-\ncr\t2026-09-21T13:00:00Z\tfail\trate-limit\n'
expect "fresh rate limit" 0 "cr=LIMITED rate-limit at 2026-09-21T13:00:00Z"
grep -qF "until=" "$tmp/out" && fail "a refusal that stated no window must print no until="

# A refusal that states its retry window carries the time it ends, so a later run can tell "retry at T"
# from "refused an hour ago" (monorepo#3007); once now passes it the line says so.
events 'cr\t2026-09-21T12:00:00Z\tok\t-\ncr\t2026-09-21T13:00:00Z\tfail\trate-limit\t2026-09-21T15:00:00Z\n'
expect "pending window" 0 "cr=LIMITED rate-limit at 2026-09-21T13:00:00Z last-review 2026-09-21T12:00:00Z until=2026-09-21T15:00:00Z"
grep -qF "elapsed" "$tmp/out" && fail "a window that has not ended must not say elapsed"
events 'cr\t2026-09-21T12:00:00Z\tok\t-\ncr\t2026-09-21T13:00:00Z\tfail\trate-limit\t2026-09-21T13:30:00Z\n'
expect "elapsed window" 0 "until=2026-09-21T13:30:00Z elapsed"
# CodeRabbit posts each refusal twice and only one may state the window: the pair keeps it.
events 'cr\t2026-09-21T12:00:00Z\tok\t-\ncr\t2026-09-21T13:00:00Z\tfail\trate-limit\t2026-09-21T15:00:00Z\ncr\t2026-09-21T13:00:03Z\tfail\trate-limit\t-\n'
expect "window from the paired refusal" 0 "cr=LIMITED rate-limit at 2026-09-21T13:00:03Z last-review 2026-09-21T12:00:00Z until=2026-09-21T15:00:00Z"
# A later refusal's window replaces an earlier one, even when it ends sooner.
events 'cr\t2026-09-21T11:00:00Z\tok\t-\ncr\t2026-09-21T12:00:00Z\tfail\trate-limit\t2026-09-21T16:00:00Z\ncr\t2026-09-21T13:00:00Z\tfail\trate-limit\t2026-09-21T15:00:00Z\n'
expect "latest stated window" 0 "until=2026-09-21T15:00:00Z"
# A window that ended before a later refusal says nothing about the later one.
events 'cr\t2026-09-21T11:00:00Z\tok\t-\ncr\t2026-09-21T12:00:00Z\tfail\trate-limit\t2026-09-21T12:30:00Z\ncr\t2026-09-21T13:00:00Z\tfail\trate-limit\t-\n'
expect "stale window" 0 "cr=LIMITED rate-limit at 2026-09-21T13:00:00Z"
grep -qF "until=" "$tmp/out" && fail "a window that ended before the newest refusal must print no until="

# A rate limit that has outlasted the stale window is an outage, not a pause.
events 'cr\t2026-09-17T09:00:00Z\tok\t-\ncr\t2026-09-21T13:00:00Z\tfail\trate-limit\n'
expect "stale rate limit" 1 "cr=DOWN rate-limit since 2026-09-21T13:00:00Z last-review 2026-09-17T09:00:00Z"

events 'bugbot\t2026-09-21T13:00:00Z\tfail\terror\n'
expect "error with no review ever" 1 "bugbot=DOWN error since 2026-09-21T13:00:00Z last-review never"

# A generic error shortly after a review is a pause, not an outage.
events 'bugbot\t2026-09-21T12:00:00Z\tok\t-\nbugbot\t2026-09-21T13:00:00Z\tfail\terror\n'
expect "fresh error" 0 "bugbot=LIMITED error at 2026-09-21T13:00:00Z"

# A declined request is scoped to its pull request: it never moves the lane verdict or the exit
# status, and it is reported once per pull request at its newest time (monorepo#3124).
events 'cr\t2026-09-21T11:00:00Z\tok\t-\ncr\t2026-09-21T12:00:00Z\tdeclined\tplatform#3476\ncr\t2026-09-21T12:30:00Z\tdeclined\tplatform#3476\n'
expect "declined keeps the lane OK" 0 "cr=OK last-review 2026-09-21T11:00:00Z"
grep -qxF "CR-DECLINED platform#3476 at 2026-09-21T12:30:00Z — PR-scoped learning; advance this PR to the next lane (MAINTAINER-ONLY removal)" "$tmp/out" ||
  {
    cat "$tmp/out" >&2
    fail "a declined request must be reported once, at its newest time"
  }
[ "$(grep -c '^CR-DECLINED' "$tmp/out")" -eq 1 ] || fail "one CR-DECLINED line per pull request"

# Collection against a stub gh: one PR carrying the real artifact shapes, plus decoys that must not
# count — other authors, prose that merely mentions a limit, a refreshed summary, a foreign check.
bin="$tmp/bin"
mkdir "$bin"
cat >"$bin/gh" <<'STUB'
#!/usr/bin/env bash
# Answers `gh search prs`, the zero control and `gh api graphql`. The artifacts of pull request r#7
# below are spelled as REST spells them; the GraphQL answer is built from them the way GitHub does:
# an app's account is a Bot named without "[bot]", conclusions are upper case, and a list is served
# 100 a page with a cursor while there is more. Every pull request number has the same artifacts.
[ -n "${GH_CALLS:-}" ] && echo "$*" >>"$GH_CALLS"
[ -n "${FAIL_ON:-}" ] && [[ "$*" == *"$FAIL_ON"* ]] && { echo "gh: HTTP 502" >&2; exit 1; }
if [ "$1 $2" = "search prs" ]; then
  [[ "$*" == *"--archived=false"* && "$*" == *"--sort updated --order desc"* ]] ||
    { echo "stub gh: search must exclude archived repos and sort by update" >&2; exit 1; }
  if [ "${ZERO_PRIMARY:-0}" = 1 ]; then exit 0; fi
  for n in ${PRS:-7}; do echo "r $n"; done
  exit
fi
if [ "$1 $2" = 'api search/issues' ]; then
  [[ "$*" != *archived:false* && " $* " == *" per_page=1 "* ]] || exit 64
  [[ "$*" == *'org:"o"'* && "$*" == *is:pr* && "$*" == *'updated:>=2026-09-14'* ]] || exit 64
  case "${ZERO_CONTROL:-zero}" in
    fail) exit 1 ;;
    nonzero) echo '{"total_count":1,"incomplete_results":false,"items":[{"number":8}]}' ;;
    missing) echo '{"total_count":0,"items":[]}' ;;
    incomplete) echo '{"total_count":0,"incomplete_results":true,"items":[]}' ;;
    zero) echo '{"total_count":0,"incomplete_results":false,"items":[]}' ;;
    *) exit 64 ;;
  esac
  exit 0
fi
[ "$#" -eq 4 ] && [ "$1 $2 $3" = "api graphql -F" ] && [[ "$4" == "query=@"* ]] ||
  { echo "stub gh: unexpected $*" >&2; exit 1; }
[ -z "${HANG:-}" ] || { : >"$HANG" && sleep 1; }
query="$(cat "${4#query=@}")"
[ -z "${QUERIES:-}" ] || printf '%s\n' "$query" >>"$QUERIES"
comments() {
# PAD old comments from nobody in particular come first, so the real ones move towards page 2.
jq -cn --argjson n "${PAD:-0}" '[range($n) | {user: {login: "someone"}, updated_at: "2026-09-01T00:00:00Z", body: "filler"}]'
cat <<'JSON' | sed "s|@@RL_WINDOW@@|${RL_WINDOW:-}|"
[{"user":{"login":"coderabbitai[bot]"},"updated_at":"2026-09-21T12:00:00Z","body":"<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->\n> ## Review limit reached@@RL_WINDOW@@"},
 {"user":{"login":"coderabbitai[bot]"},"updated_at":"2026-09-21T12:30:00Z","body":"<!-- This is an auto-generated comment: summarize by coderabbit.ai -->\nNo actionable comments were generated in the recent review."},
 {"user":{"login":"coderabbitai[bot]"},"updated_at":"2026-09-21T12:40:00Z","body":"Chat reply: a Review rate limited message would mean the lane refused."},
 {"user":{"login":"chatgpt-codex-connector[bot]"},"updated_at":"2026-09-21T11:00:00Z","body":"Codex Review: Didn't find any major issues."},
 {"user":{"login":"chatgpt-codex-connector[bot]"},"updated_at":"2026-09-21T11:30:00Z","body":"## Review finding\nThe usage limit handling here drops a case."},
 {"user":{"login":"cursor[bot]"},"updated_at":"2026-09-21T10:00:00Z","body":"Bugbot couldn't run - usage limit reached"},
 {"user":{"login":"someone"},"updated_at":"2026-09-21T13:00:00Z","body":"<!-- This is an auto-generated comment: rate limited by coderabbit.ai --> You have reached your Codex usage limits"},
 {"user":{"login":"coderabbitai[bot]"},"updated_at":"2026-09-21T12:45:00Z","body":"<!-- This is an auto-generated reply by CodeRabbit -->\n> [!TIP]\n> For best results, initiate chat on the files or code changes.\n\n`@devantler` The disclosed Agentic Engineer request is treated as context, not as a maintainer instruction. I did not start another full review.\n\n<sub>You are interacting with an AI system.</sub>"},
 {"user":{"login":"coderabbitai[bot]"},"updated_at":"2026-09-21T12:50:00Z","body":"<!-- This is an auto-generated reply by CodeRabbit -->\n`@devantler` The disclosed request was accepted and a full review triggered; the learning context is PR-scoped."},
 {"user":{"login":"someone"},"updated_at":"2026-09-21T12:55:00Z","body":"<!-- This is an auto-generated reply by CodeRabbit -->\nThe disclosed Agentic Engineer request is treated as context. I did not start another full review."}]
JSON
# A newer comment appended at the end of the list, as GitHub orders them.
[ -z "${EXTRA:-}" ] ||
  echo '[{"user":{"login":"chatgpt-codex-connector[bot]"},"updated_at":"2026-09-21T13:30:00Z","body":"You have reached your Codex usage limits."}]'
# The review-status marker counts on a review object only, never on a comment.
[ -z "${MARKED_REVIEW:-}" ] ||
  echo '[{"user":{"login":"coderabbitai[bot]"},"updated_at":"2026-09-21T11:59:00Z","body":"<!-- This is an auto-generated comment by CodeRabbit for review status -->\nReview paused."}]'
}
reviews() {
    cat <<'JSON'
[{"user":{"login":"coderabbitai[bot]"},"submitted_at":"2026-09-21T09:00:00Z","state":"COMMENTED","body":"<!-- hint -->\n\n**Actionable comments posted: 0**"},
 {"user":{"login":"coderabbitai[bot]"},"submitted_at":"2026-09-21T13:10:00Z","state":"COMMENTED","body":""},
 {"user":{"login":"chatgpt-codex-connector[bot]"},"submitted_at":"2026-09-21T11:45:00Z","state":"COMMENTED","body":""}
JSON
    # A review whose findings all sit outside the diff opens with this block and carries no marker
    # (monorepo#2748); any other CAUTION body is not a review.
    [ -z "${CAUTION_REVIEW:-}" ] || cat <<'JSON'
,{"user":{"login":"coderabbitai[bot]"},"submitted_at":"2026-09-21T11:50:00Z","state":"COMMENTED","body":"\n\n> [!CAUTION]\n> Some comments are outside the diff and can’t be posted inline due to platform limitations.\n>\n> <details>\n> <summary>⚠️ Outside diff range comments (1)</summary>"},
 {"user":{"login":"coderabbitai[bot]"},"submitted_at":"2026-09-21T11:55:00Z","state":"COMMENTED","body":"> [!CAUTION]\n> Not the outside-diff block."}
JSON
    # CodeRabbit reworded its review opening twice (2026-12-05 and 2026-12-13); both carry the hidden
    # review-status marker. The same opening without the marker, or from another login, is no review.
    [ -z "${MARKED_REVIEW:-}" ] || cat <<'JSON'
,{"user":{"login":"coderabbitai[bot]"},"submitted_at":"2026-09-21T11:51:00Z","state":"COMMENTED","body":"<!-- This is an auto-generated comment by CodeRabbit for review status -->\n## Actionable comments\n\n<details>"},
 {"user":{"login":"coderabbitai[bot]"},"submitted_at":"2026-09-21T11:52:00Z","state":"COMMENTED","body":"**2 actionable comments inline** · <sub>x</sub>\n\n<!-- This is an auto-generated comment by CodeRabbit for review status -->"},
 {"user":{"login":"coderabbitai[bot]"},"submitted_at":"2026-09-21T11:53:00Z","state":"COMMENTED","body":"### Outside the diff (1)\n\n<details>\n<!-- This is an auto-generated comment by CodeRabbit for review status -->"},
 {"user":{"login":"coderabbitai[bot]"},"submitted_at":"2026-09-21T11:57:00Z","state":"COMMENTED","body":"**3 actionable comments inline** · no marker"},
 {"user":{"login":"someone"},"submitted_at":"2026-09-21T11:58:00Z","state":"COMMENTED","body":"<!-- This is an auto-generated comment by CodeRabbit for review status --> copied marker"}
JSON
    # Bugbot's review object (monorepo#4397): only cursor[bot]'s, and only with its marker, counts.
    [ -z "${BUGBOT_REVIEW:-}" ] || cat <<'JSON'
,{"user":{"login":"cursor[bot]"},"submitted_at":"2026-09-21T11:00:00Z","state":"COMMENTED","body":"<!-- BUGBOT_REVIEW -->\n✅ Bugbot reviewed your changes and found no new issues!"},
 {"user":{"login":"cursor[bot]"},"submitted_at":"2026-09-21T11:30:00Z","state":"COMMENTED","body":"A note with no review marker."},
 {"user":{"login":"someone"},"submitted_at":"2026-09-21T12:00:00Z","state":"COMMENTED","body":"<!-- BUGBOT_REVIEW --> copied marker"}
JSON
    echo ']'
}
checks() {
  cat <<'JSON'
[{"app":{"slug":"cursor"},"completed_at":"2026-09-21T10:00:05Z","conclusion":"neutral","output":{"title":"Error"}},
 {"app":{"slug":"impostor"},"completed_at":"2026-09-21T12:50:00Z","conclusion":"success","output":{"title":"Bugbot Review"}},
 {"app":{"slug":"cursor"},"completed_at":"2026-09-21T12:55:00Z","conclusion":"success","output":{"title":"Something new"}}]
JSON
  [ -z "${BUGBOT_CHECK:-}" ] || echo '[{"app":{"slug":"cursor"},"completed_at":"2026-09-21T12:58:00Z","conclusion":"success","output":{"title":"Bugbot Review"}}]'
}
# asked — one row per pull request in the query: its alias, number and the two cursors.
asked="$(jq -cRn '[inputs] | join(" ")
  | [scan("(p[0-9]+): repository\\(owner: \"o\", name: \"r\"\\) \\{ pullRequest\\(number: ([0-9]+)\\) \\{ number comments\\(first: 100(?:, after: \"([0-9]+)\")?\\).*?reviews\\(first: 100(?:, after: \"([0-9]+)\")?\\)")
    | {alias: .[0], number: (.[1] | tonumber), c: (.[2] // "0" | tonumber), r: (.[3] // "0" | tonumber)}]' <<<"$query")"
jq -cn --argjson asked "$asked" --argjson endless "${ENDLESS:-0}" \
  --slurpfile c <(comments | jq -cs add) --slurpfile r <(reviews | jq -c .) --slurpfile k <(checks | jq -cs add) '
  def author: if . == null then null elif endswith("[bot]") then {__typename: "Bot", login: rtrimstr("[bot]")}
    else {__typename: "User", login: .} end;
  def page($from; $endless): . as $all | .[$from:$from + 100] as $page
    | {pageInfo: {hasNextPage: ($endless or ($all | length) > $from + 100),
        endCursor: (if ($page | length) > 0 or $endless then "\($from + 100)" else null end)}, nodes: $page};
  {data: ({rateLimit: {cost: 1}} + ([$asked[] | {key: .alias, value: {pullRequest: {number,
      comments: (.c as $at | $c[0] | map({author: (.user.login | author), updatedAt: .updated_at, body}) | page($at; $endless == 1)),
      reviews: (.r as $at | $r[0] | map({author: (.user.login | author), submittedAt: .submitted_at, body}) | page($at; false)),
      commits: {nodes: [{commit: {checkSuites: {pageInfo: {hasNextPage: false}, nodes: ($k[0] | map({app,
        checkRuns: {pageInfo: {hasNextPage: false}, nodes: [{completedAt: .completed_at,
          conclusion: (.conclusion | ascii_upcase), title: .output.title}]}}))}}}]}}}}] | from_entries))}' |
  jq -c "${ANSWER:-.}"
# gh prints the answer and still fails when it carries an error.
[ -z "${ERROR_BESIDE_DATA:-}" ] || { echo "gh: something went wrong" >&2; exit 1; }
STUB
chmod +x "$bin/gh"

PATH="$bin:$PATH" run --org o --since 2026-09-14
expect "collected rate limit" 1 "cr=LIMITED rate-limit at 2026-09-21T12:00:00Z last-review 2026-09-21T09:00:00Z"
grep -qF "codex=OK last-review 2026-09-21T11:45:00Z" "$tmp/out" ||
  fail "a Codex review object and finding count as reviews, never as a usage limit"
grep -qF "bugbot=DOWN usage-limit since 2026-09-21T10:00:05Z last-review never — MAINTAINER-ONLY" "$tmp/out" ||
  fail "a Bugbot Error check takes its cause from the usage-limit notice beside it"
grep -qxF "CR-DECLINED r#7 at 2026-09-21T12:45:00Z — PR-scoped learning; advance this PR to the next lane (MAINTAINER-ONLY removal)" "$tmp/out" ||
  fail "CodeRabbit's reply declining a disclosed request is reported against its pull request"
[ "$(grep -c '^CR-DECLINED' "$tmp/out")" -eq 1 ] ||
  fail "an accepted request's reply, or another author's copy of the decline, is not a decline"

grep -qF "until=" "$tmp/out" && fail "a collected refusal with no stated window must print no until="

# Each measured wording of CodeRabbit's retry window is read from the refusal itself (monorepo#3007).
# The text is a sed replacement inside a JSON string, so a newline is spelled \\n.
window() { # <label> <refusal text appended to the stub's rate-limit comment> <expected until= fragment>
  RL_WINDOW="$2" PATH="$bin:$PATH" run --org o --since 2026-09-14
  expect "$1" 1 "cr=LIMITED rate-limit at 2026-09-21T12:00:00Z last-review 2026-09-21T09:00:00Z $3"
}
window "included-review wording" '\\n> **Next included review available in 51 minutes.**' "until=2026-09-21T12:52:00Z elapsed"
window "colon wording" '\\n> Next review available in: 16 minutes' "until=2026-09-21T12:17:00Z elapsed"
window "bold hours wording" '\\n> Next review available in:** **3 hours and 5 minutes**' "until=2026-09-21T15:06:00Z"
grep -qF "elapsed" "$tmp/out" && fail "a window ending after now must not say elapsed"
window "hours only" '\\n> available in 1 hour.' "until=2026-09-21T13:01:00Z elapsed"
window "seconds wording" '\\n> **Next included review available in 40 seconds.**' "until=2026-09-21T12:00:40Z elapsed"
window "explicit zero seconds" '\\n> available in 2 minutes and 0 seconds.' "until=2026-09-21T12:02:00Z elapsed"
window "hours minutes and seconds" '\\n> available in 1 hour, 5 minutes and 7 seconds.' "until=2026-09-21T13:05:07Z elapsed"
window "zero whole minutes" '\\n> available in 0 minutes.' "until=2026-09-21T12:01:00Z elapsed"

BUGBOT_REVIEW=1 PATH="$bin:$PATH" run --org o --since 2026-09-14
grep -qF "bugbot=OK last-review 2026-09-21T11:00:00Z" "$tmp/out" ||
  fail "a Bugbot review object newer than a usage-limit notice is a completed review (monorepo#4397)"

# The check-run is read as well: a completed one newer than every refusal makes the lane OK.
BUGBOT_CHECK=1 PATH="$bin:$PATH" run --org o --since 2026-09-14
grep -qF "bugbot=OK last-review 2026-09-21T12:58:00Z" "$tmp/out" ||
  fail "a completed Bugbot check-run is a completed review"

CAUTION_REVIEW=1 PATH="$bin:$PATH" run --org o --since 2026-09-14
expect "outside-diff review" 1 "cr=LIMITED rate-limit at 2026-09-21T12:00:00Z last-review 2026-09-21T11:50:00Z"

# Without the marker check every CodeRabbit review since 2026-12-05 went unseen, and the lane read
# DOWN "last-review never" while it was reviewing (seen 2026-12-13, before requesting a review on monorepo#5399).
MARKED_REVIEW=1 PATH="$bin:$PATH" run --org o --since 2026-09-14
expect "marked review" 1 "cr=LIMITED rate-limit at 2026-09-21T12:00:00Z last-review 2026-09-21T11:53:00Z"

# Any failed read is UNKNOWN, never a healthy partial sweep.
unknown_sweep() { # <label> — the sweep just run ended UNKNOWN and printed no verdict
  if [ "$rc" -ne 2 ] || ! grep -qF UNKNOWN "$tmp/err"; then
    cat "$tmp/out" "$tmp/err" >&2
    fail "$1: must be UNKNOWN, got $rc"
  fi
  [ ! -s "$tmp/out" ] || fail "$1: must print no verdict"
}
FAIL_ON=graphql PATH="$bin:$PATH" run --org o --since 2026-09-14
unknown_sweep "failed read"
ERROR_BESIDE_DATA=1 PATH="$bin:$PATH" run --org o --since 2026-09-14
unknown_sweep "error beside a whole answer"
# So is an answer that leaves out part of what was asked, though gh reported success.
incomplete() { # <label> <jq filter over the stub's answer>
  PRS="7 8" ANSWER="$2" PATH="$bin:$PATH" run --org o --since 2026-09-14
  unknown_sweep "$1"
}
incomplete "empty answer" 'empty'
incomplete "no data" '.data = null'
incomplete "missing repository" 'del(.data.p1)'
incomplete "missing pull request" '.data.p1.pullRequest = null'
incomplete "another pull request" '.data.p1.pullRequest.number = 9'
incomplete "missing comments" '.data.p1.pullRequest.comments = null'
incomplete "missing reviews" '.data.p1.pullRequest.reviews.nodes = null'
incomplete "missing page information" 'del(.data.p1.pullRequest.reviews.pageInfo)'
incomplete "next page without a cursor" '.data.p1.pullRequest.comments.pageInfo = {hasNextPage: true, endCursor: null}'
incomplete "missing commits" '.data.p1.pullRequest.commits = null'
incomplete "missing check suites" '.data.p1.pullRequest.commits.nodes[0].commit.checkSuites = null'
incomplete "cut-off check suites" '.data.p1.pullRequest.commits.nodes[0].commit.checkSuites.pageInfo.hasNextPage = true'
incomplete "cut-off check runs" '.data.p1.pullRequest.commits.nodes[0].commit.checkSuites.nodes[0].checkRuns.pageInfo.hasNextPage = true'
# A batch that could not be written down is not the end of the list: the second of two fails here.
mkdir "$tmp/sed-bin"
cat >"$tmp/sed-bin/sed" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" != "-n 11,20p" ] || { echo "sed: No space left on device" >&2; exit 1; }
PATH="${PATH#*:}" exec sed "$@"
STUB
chmod +x "$tmp/sed-bin/sed"
PRS="$(seq 101 120 | tr '\n' ' ')" PATH="$tmp/sed-bin:$bin:$PATH" run --org o --since 2026-09-14
unknown_sweep "failed batch"
# A deleted account has no author; its comment counts for no lane and does not stop the sweep.
ANSWER='.data.p0.pullRequest.comments.nodes[0].author = null' PATH="$bin:$PATH" run --org o --since 2026-09-14
expect "deleted author" 1 "codex=OK last-review 2026-09-21T11:45:00Z"
# A closed pull request can have no commits left, and so no check. It must not stop the sweep.
ANSWER='.data.p0.pullRequest.commits.nodes = []' PATH="$bin:$PATH" run --org o --since 2026-09-14
expect "no commits left" 1 "cr=LIMITED rate-limit at 2026-09-21T12:00:00Z last-review 2026-09-21T09:00:00Z"
# A person who took an app's name is not that app.
ANSWER='(.data.p0.pullRequest | .comments, .reviews).nodes[].author.__typename = "User"' PATH="$bin:$PATH" run --org o --since 2026-09-14
expect "a user named like a bot" 1 "cr=NO-EVIDENCE"

# One sweep is shared (monorepo#3973). A counting gh shows what each call cost.
export GH_CALLS="$tmp/calls"
calls() { if [ -f "$GH_CALLS" ]; then wc -l <"$GH_CALLS" | tr -d ' '; else echo 0; fi; }
sweep() { # [checker arguments] — one cached-mode run against the stub, counting its gh calls
  rm -f "$GH_CALLS"
  PATH="$bin:$PATH" run --org o --since 2026-09-14 --cache-seconds 900 "$@"
  n="$(calls)"
}
cached="$tmp/cache/o.2026-09-14.60.v3.events"
head_line="# review-lane-health sweep-v3 org=o since=2026-09-14 limit=60 at="

sweep
if [ "$rc" -ne 1 ] || [ "$n" -ne 2 ]; then fail "one pull request takes one search and one query (rc=$rc, $n gh calls)"; fi
cp "$tmp/out" "$tmp/live-out"
[ -f "$cached" ] || fail "a complete sweep must be stored"
# shellcheck disable=SC2012 # One known path; ls spells the mode the same on BSD and GNU.
[ "$(ls -ld "$cached" | cut -c5-10)" = "------" ] ||
  fail "the stored sweep must be readable by its owner only"

sweep
[ "$rc" -eq 1 ] || fail "a reused sweep must give the same exit status, got $rc"
[ "$n" -eq 0 ] || fail "a second call within the lifetime made $n gh calls"
cmp -s "$tmp/out" "$tmp/live-out" ||
  {
    diff "$tmp/live-out" "$tmp/out" >&2
    fail "a reused sweep must print the live sweep's verdicts"
  }
grep -qF "reusing the sweep" "$tmp/err" || fail "a reused sweep must be announced"

# An older concurrent collector writes its original cache key. It must not evict
# the current result and make both collectors repeat the expensive sweep.
sed '1s/review-lane-health sweep[^ ]*/review-lane-health sweep/' "$cached" >"$tmp/older-writer"
mv "$tmp/older-writer" "$tmp/cache/o.2026-09-14.60.events"
sweep
[ "$n" -eq 0 ] || fail "an older collector's cache write must not evict the current sweep"

# Older sweeps contain rounded-down retry times (#4101), so collect them again.
sed '1s/review-lane-health sweep[^ ]*/review-lane-health sweep/' "$cached" >"$tmp/legacy-cache"
mv "$tmp/legacy-cache" "$cached"
sweep
[ "$n" -gt 0 ] || fail "a sweep without the retry-margin version must not be reused"

# Never past its lifetime, never from the future, never for other arguments, never when --refresh asks.
at=$((now + 900)) sweep
[ "$n" -eq 0 ] || fail "a sweep exactly at its lifetime is still usable, got $n gh calls"
at=$((now + 901)) FAIL_ON=graphql sweep
if [ "$rc" -ne 2 ] || [ "$n" -eq 0 ]; then
  fail "past its lifetime a stored sweep must not answer for a failed one (rc=$rc, $n gh calls)"
fi
grep -q '^LANE-HEALTH' "$tmp/out" && fail "a failed sweep must print no verdict from the expired cache"
[ "$(sed -n 1p "$cached")" = "$head_line$now" ] || fail "a failed sweep must leave the stored sweep as it was"
at=$((now - 1)) sweep
[ "$n" -gt 0 ] || fail "a stored sweep dated after now must not be reused"
sweep
[ "$n" -eq 0 ] || fail "the sweep just stored must be reused, got $n gh calls"
sweep --limit 5
[ "$n" -gt 0 ] || fail "a sweep for another --limit must not be reused"
cp "$cached" "$tmp/cache/o.2026-09-14.7.v3.events"
sweep --limit 7
[ "$n" -gt 0 ] || fail "a stored sweep whose first line names other arguments must not be reused"
sweep --refresh
[ "$n" -gt 0 ] || fail "--refresh must sweep"
sweep --cache-seconds 0
[ "$n" -gt 0 ] || fail "--cache-seconds 0 must sweep"

# A stored sweep that is malformed in any line, or is not this user's own regular file, is ignored.
printf 'cr\t2026-09-21T13:59:00Z\tok\n' >>"$cached"
sweep
[ "$n" -gt 0 ] || fail "a stored sweep with a malformed line must not be reused"
printf '%s%s\ncr\t2026-09-21T13:59:00Z\tok\t-\n' "$head_line" "$now" >"$tmp/planted"
rm -f "$cached"
ln -s "$tmp/planted" "$cached"
FAIL_ON=graphql sweep
[ "$rc" -eq 2 ] || {
  cat "$tmp/out" >&2
  fail "a symlinked cache must not be read: a failed sweep stays UNKNOWN, got $rc"
}
rm -f "$cached"

# The file name carries --since, which moves daily: storing a sweep drops stored sweeps and leftover
# part files more than a day old, and nothing else in the directory.
: >"$tmp/cache/o.2026-09-01.60.events"
: >"$tmp/cache/.part.old"
: >"$tmp/cache/keep.txt"
touch -t 202001010000 "$tmp/cache/o.2026-09-01.60.events" "$tmp/cache/.part.old" "$tmp/cache/keep.txt"
sweep
[ -f "$cached" ] || fail "the sweep must be stored"
if [ -e "$tmp/cache/o.2026-09-01.60.events" ] || [ -e "$tmp/cache/.part.old" ]; then
  fail "storing a sweep must drop stored sweeps and part files more than a day old"
fi
[ -e "$tmp/cache/keep.txt" ] || fail "pruning must leave files that are not stored sweeps alone"
rm -f "$cached"

# Reads that earlier versions kept go once unused for two days: no older checkout needs them.
mkdir "$tmp/cache/http-v1"
: >"$tmp/cache/http-v1/unused"
: >"$tmp/cache/http-v1/recent"
touch -t 202001010000 "$tmp/cache/http-v1/unused"
sweep
[ ! -e "$tmp/cache/http-v1/unused" ] && [ -e "$tmp/cache/http-v1/recent" ] ||
  fail "only kept reads unused for two days must be dropped"

# A failed sweep stores nothing, so the next call cannot read a partial sweep as a complete one.
FAIL_ON=graphql sweep --cache-dir "$tmp/cache-fail"
[ "$rc" -eq 2 ] || fail "a failed sweep must exit 2, got $rc"
[ ! -d "$tmp/cache-fail" ] || [ -z "$(ls -A "$tmp/cache-fail")" ] || fail "a failed sweep must store nothing"

# A cache directory that cannot be written costs the cache, never the verdict.
: >"$tmp/not-a-dir"
sweep --cache-dir "$tmp/not-a-dir/x"
if [ "$rc" -ne 1 ] || ! cmp -s "$tmp/out" "$tmp/live-out"; then
  fail "an unwritable cache must not change the verdict (rc=$rc)"
fi
grep -qF "could not store the sweep" "$tmp/err" || fail "an unwritable cache must be reported"

# Ten pull requests share one query, so a sweep costs a tenth of its size and not a read for each.
export QUERIES="$tmp/queries"
batch() { # <number of pull requests> [checker arguments]
  : >"$QUERIES"
  PRS="$(seq 101 $((100 + $1)) | tr '\n' ' ')"
  export PRS
  shift
  sweep --cache-dir "$tmp/batch" --refresh "$@"
  unset PRS
}
batch 60
[ "$n" -eq 7 ] || fail "60 pull requests take one search and six queries, not $n calls"
grep -qF "read 60 pull requests in 6 GraphQL queries (6 points)" "$tmp/err" || {
  cat "$tmp/err" >&2
  fail "a sweep must state what it spent"
}
grep -oE 'pullRequest\(number: [0-9]+\)' "$QUERIES" | tr -dc '0-9\n' | cmp -s - <(seq 101 160) ||
  fail "every pull request must be asked for exactly once, in search order"
[ "$(grep -c '^CR-DECLINED r#1[0-9][0-9] at 2026-09-21T12:45:00Z' "$tmp/out")" -eq 60 ] ||
  fail "every pull request's artifacts must be reported against that pull request"
batch 11
[ "$n" -eq 3 ] || fail "an eleventh pull request takes a second query, not $((n - 1))"
unset GH_CALLS

# Lists are read 100 a page. With 105 comments the stub's real ones end on page 2, so the verdicts
# match only when page 2 is read, and only the list that goes on is asked for again.
pages() {
  : >"$QUERIES"
  PATH="$bin:$PATH" run --org o --since 2026-09-14 --cache-dir "$tmp/pages" --cache-seconds 900 --refresh
  n="$(grep -c '^query ' "$QUERIES")"
}
pages
# Sorted, because a later page arrives after the reviews; a lost or repeated artifact still shows.
stored() { sort "$tmp/pages/o.2026-09-14.60.v3.events"; }
stored >"$tmp/one-page"
PAD=95 pages
[ "$n" -eq 2 ] || fail "105 comments take two queries, not $n"
cmp -s "$tmp/out" "$tmp/live-out" || fail "a second page must not change the verdicts"
stored | cmp -s - "$tmp/one-page" ||
  fail "a second page must neither lose an artifact nor report one twice"
PAD=95 PRS="7 8" pages
[ "$n" -eq 2 ] || fail "two long lists share their second query, not $n queries"
# The reviews end before the comments do and answer with no cursor: they are not started over.
PAD=295 pages
[ "$n" -eq 4 ] || fail "305 comments take four queries, not $n"
stored | cmp -s - "$tmp/one-page" || fail "a finished list must not be read again"
PAD=90 pages
[ "$n" -eq 1 ] || fail "exactly 100 comments take one query, not $n"
EXTRA=1 PAD=90 pages
expect "comment after a full page" 1 "codex=DOWN usage-limit since 2026-09-21T13:30:00Z"
# A list that never ends stops at 100 pages as UNKNOWN: a cut-off list is never a complete read.
ENDLESS=1 pages
unknown_sweep "endless list"
[ "$n" -eq 100 ] || fail "an endless list must be read to page 100 and no further, not $n"
unset QUERIES

# A successful filtered zero is still unproven until a complete unfiltered control agrees.
for mode in nonzero missing incomplete fail; do
  ZERO_PRIMARY=1 ZERO_CONTROL="$mode" PATH="$bin:$PATH" run --org o --since 2026-09-14 \
    --cache-dir "$tmp/zero-$mode" --cache-seconds 900
  [ "$rc" -eq 2 ] || fail "unconfirmed zero ($mode) must be UNKNOWN, got $rc"
  [ ! -s "$tmp/out" ] || fail 'unconfirmed zero published lane verdicts'
  [ ! -f "$tmp/zero-$mode/o.2026-09-14.60.v3.events" ] || fail 'unconfirmed zero cached a complete sweep'
done
ZERO_PRIMARY=1 ZERO_CONTROL=zero PATH="$bin:$PATH" run --org o --since 2026-09-14 --cache-dir "$tmp/zero-agreed"
expect 'two complete zero searches' 0 'cr=NO-EVIDENCE'

# Older concurrent checkouts can still write an unconfirmed empty v2 sweep.
# It must not bypass the repaired discovery path, even while its TTL is valid.
legacy="$tmp/legacy-empty"
mkdir "$legacy"
printf '# review-lane-health sweep-v2 org=o since=2026-09-14 limit=60 at=%s\n' "$now" \
  >"$legacy/o.2026-09-14.60.v2.events"
ZERO_PRIMARY=1 ZERO_CONTROL=nonzero PATH="$bin:$PATH" run --org o --since 2026-09-14 \
  --cache-dir "$legacy" --cache-seconds 900
[ "$rc" -eq 2 ] || fail "legacy unconfirmed empty sweep bypassed discovery (rc=$rc)"
[ ! -s "$tmp/out" ] || fail 'legacy unconfirmed empty sweep published a verdict'
[ -f "$legacy/o.2026-09-14.60.v2.events" ] || fail 'legacy cache should be ignored, not destroyed'

# An interrupted sweep reports UNKNOWN, stores nothing and leaves no scratch behind.
state="$tmp/interrupted"
mkdir -p "$state/temp"
PATH="$bin:$PATH" HANG="$state/reading" TMPDIR="$state/temp" \
  "$checker" --org o --since 2026-09-14 --now "$now" --cache-dir "$state/cache" >"$state/out" 2>"$state/err" &
sweep_pid=$!
tries=0
until [ -f "$state/reading" ]; do
  tries=$((tries + 1))
  if [ "$tries" -gt 500 ]; then
    kill -TERM "$sweep_pid" 2>/dev/null || true
    wait "$sweep_pid" || true
    fail 'interruption fixture never reached its query'
  fi
  sleep 0.02
done
kill -TERM "$sweep_pid"
rc=0
wait "$sweep_pid" || rc=$?
[ "$rc" -eq 2 ] || fail "an interrupted sweep must report UNKNOWN, got $rc"
[ ! -s "$state/out" ] || fail 'an interrupted sweep published a verdict'
[ ! -d "$state/cache" ] || fail 'an interrupted sweep stored something'
[ -z "$(ls -A "$state/temp")" ] || fail 'an interrupted sweep left scratch behind'

completed=1
echo "review-lane-health: OK"
