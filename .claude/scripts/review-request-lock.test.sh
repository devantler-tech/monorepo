#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/plugin-consumption/agent-instances.json
# test-inputs: .claude/scripts/agent-claim-sweep.sh .claude/scripts/agent-claim-sweep.test.sh
# test-inputs: .claude/scripts/agent-claim.sh .claude/scripts/agent-claim.test.sh
# test-inputs: .claude/scripts/claim-lease-timeline-contract.test.sh
# test-inputs: .claude/scripts/contract-text.sh .github/workflows/ci.yaml AGENTS.md
# Hermetic test for review-request-lock.sh (monorepo#2894).
#
# `gh` is stubbed on PATH by a small ref store that behaves like the GitHub REST git API:
# creating a ref that exists fails with HTTP 422 "Reference already exists", and the create is
# atomic (O_EXCL via noclobber), so the race cases exercise a real race rather than a sequence.
# The stub offers NO ref update, so any code path that relies on a non-atomic update fails here.
# No network, no token.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lock="${script_dir}/review-request-lock.sh"
tmp="$(mktemp -d)"
review_lock_test_finished=0
cleanup() {
  local rc=$?
  rm -rf "$tmp"
  if [ "$review_lock_test_finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "review-request-lock.test: aborted before finishing; reporting failure rather than a clean pass" >&2
    rc=1
  fi
  exit "$rc"
}
trap cleanup EXIT

store="$tmp/store"
mkdir -p "$tmp/bin" "$store/refs" "$store/objects" "$store/pulls"
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Minimal GitHub REST stand-in for the git refs, tags and pulls endpoints.
set -euo pipefail
store="${GH_STUB_STORE:?}"
[ "$1" = api ] || { echo "stub: only 'gh api' is supported" >&2; exit 1; }
shift
method=GET path="" paginate=0 declare_ref="" declare_sha="" message=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    --jq) shift 2 ;;
    --paginate) paginate=1; shift ;;
    -f | -F)
      case "$2" in
        ref=*) declare_ref="${2#ref=}" ;;
        sha=*) declare_sha="${2#sha=}" ;;
        message=*) message="${2#message=}" ;;
      esac
      shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
if [ -n "${GH_STUB_FAIL:-}" ] && [[ "${method} ${path}" == *${GH_STUB_FAIL}* ]]; then
  echo '{"message":"Server Error","status":"502"}'; echo "gh: Server Error (HTTP 502)" >&2; exit 1
fi
rest="${path#repos/o/r/}"
rest="${rest#repos/devantler-tech/fixture/}"
case "${method} ${rest}" in
  "GET user")
    printf '{"login":"%s","type":"User"}\n' "${GH_STUB_USER:-devantler}" ;;
  "POST git/tags")
    sha="$(printf 'tag %s %s' "$message" "$RANDOM$RANDOM" | shasum | cut -c1-40)"
    printf '%s' "$message" >"$store/objects/$sha"
    echo "$sha" ;;
  "POST git/refs")
    f="$store/${declare_ref}"
    mkdir -p "$(dirname "$f")"
    if ! (set -o noclobber; printf '%s' "$declare_sha" >"$f") 2>/dev/null; then
      echo '{"message":"Reference already exists","status":"422"}'
      echo "gh: Reference already exists (HTTP 422)" >&2
      exit 1
    fi
    echo "$declare_ref" ;;
  "DELETE git/refs/"*)
    f="$store/refs/${rest#git/refs/}"
    [ -f "$f" ] || { echo '{"message":"Not Found"}'; exit 1; }
    rm -f "$f" ;;
  "GET git/ref/"*)
    f="$store/refs/${rest#git/ref/}"
    [ -f "$f" ] || { echo '{"message":"Not Found","status":"404"}'; exit 1; }
    cat "$f"; echo ;;
  "GET git/tags/"*)
    f="$store/objects/${rest#git/tags/}"
    [ -f "$f" ] || { echo '{"message":"Not Found"}'; exit 1; }
    cat "$f" ;;
  "GET git/matching-refs/"*)
    prefix="${rest#git/matching-refs/}"
    # Without --paginate only the first page (GH_STUB_PAGE refs) comes back, as on GitHub.
    limit=1000000
    [ "$paginate" = 1 ] || limit="${GH_STUB_PAGE:-1000000}"
    (cd "$store" && find refs -type f | sort -t/ -k5,5n -k1,4 | while IFS= read -r r; do
      case "$r" in "refs/${prefix}"*) echo "$r" ;; esac
    done) | head -n "$limit" ;;
  "GET pulls/"*)
    f="$store/pulls/${rest#pulls/}"
    [ -f "$f" ] || { echo '{"message":"Not Found"}'; exit 1; }
    printf '%s\n' "${rest#pulls/}" >>"$store/pull-reads"
    cat "$f"; echo
    if [ "${rest#pulls/}" = "${GH_STUB_PULL_HINT:-}" ]; then
      echo "hint: use gh event listen to follow this open pull request" >&2
    fi ;;
  *) echo "stub: unsupported ${method} ${path}" >&2; exit 1 ;;
esac
STUB
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_STUB_STORE="$store"

head_a='0123456789abcdef0123456789abcdef01234567'
head_b='89abcdef0123456789abcdef0123456789abcdef'
fails=0
bad() {
  echo "FAIL: $*" >&2
  fails=$((fails + 1))
}

# expect <label> <want-exit> <want-substring|-> <args...>
expect() {
  local label="$1" want_rc="$2" want="$3" rc=0 out
  shift 3
  out="$("$lock" "$@" 2>&1)" || rc=$?
  if [ "$rc" -ne "$want_rc" ]; then
    bad "${label}: expected exit ${want_rc}, got ${rc}: ${out}"
  elif [ "$want" != "-" ] && [[ "$out" != *"$want"* ]]; then
    bad "${label}: output lacks '${want}': ${out}"
  else
    echo "  ok   ${label}"
  fi
}

# acq <label> <want-exit> <want> <pr> <head> <provider> <owner> [extra...]
acq() {
  local label="$1" rc="$2" want="$3" pr="$4" h="$5" p="$6" o="$7"
  shift 7
  expect "$label" "$rc" "$want" acquire --repo o/r --pr "$pr" --head "$h" --provider "$p" --owner "$o" "$@"
}

lock_dir() { printf '%s' "$store/refs/agent-review-lock/$1/$2"; }
generations() { find "$(lock_dir "$1" "$2")" -type f 2>/dev/null | sed 's#.*/##' | sort -n; }
has_lock() { [ -n "$(generations "$1" "$2")" ]; }
lock_field_of() { # lock_field_of <field> <pr> <head> — a field recorded in the newest generation
  local g sha
  g="$(generations "$2" "$3" | tail -n 1)"
  sha="$(cat "$(lock_dir "$2" "$3")/$g")"
  sed -n "s/^$1=//p" "$store/objects/$sha"
}
lock_owner_of() { lock_field_of owner "$@"; }
lock_lane_of() { lock_field_of lane "$@"; }

# The fixture registry: `cursor-cloud` contains a hyphen, so the longest matching namespace must win.
registry="$tmp/agent-instances.json"
cat >"$registry" <<'JSON'
{"version":1,"instances":{
  "claude-local":{"namespace":"claude"},
  "codex-local":{"namespace":"codex"},
  "cursor-local":{"namespace":"cursor"},
  "cursor-cloud":{"namespace":"cursor-cloud"}}}
JSON
export AGENT_INSTANCES_FILE="$registry"

# race <n> <label> <pr> <head> <now> <owner-prefix> — n simultaneous acquires; sets winners/losers/winner.
race() {
  local n="$1" label="$2" pr="$3" h="$4" now="$5" prefix="$6" i
  for i in $(seq 1 "$n"); do
    (
      rc=0
      REVIEW_LOCK_NOW="$now" "$lock" acquire --repo o/r --pr "$pr" --head "$h" --provider cr \
        --owner "${prefix}-$i" >"$tmp/${prefix}-$i.out" 2>&1 || rc=$?
      echo "$rc" >"$tmp/${prefix}-$i.rc"
    ) &
  done
  wait
  winners=0 losers=0 winner=""
  for i in $(seq 1 "$n"); do
    case "$(cat "$tmp/${prefix}-$i.rc")" in
    0)
      winners=$((winners + 1))
      winner="${prefix}-$i"
      ;;
    1) losers=$((losers + 1)) ;;
    *) bad "${label}: ${prefix}-$i exited unexpectedly: $(cat "$tmp/${prefix}-$i.out")" ;;
    esac
  done
}

export REVIEW_LOCK_NOW=1000000

echo "acquire:"
acq "a fresh key is acquired" 0 "ACQUIRED agent-review-lock/7/${head_a}/1 owner=claude-run1 provider=cr" 7 "$head_a" cr claude-run1
[ "$(lock_owner_of 7 "$head_a")" = claude-run1 ] || bad "the lock object does not record its owner"
acq "the owner re-acquiring its own lock proceeds (a retry is not a duplicate)" 0 "HELD" 7 "$head_a" cr claude-run1
acq "the owner moving to the next provider keeps its lock" 0 "HELD agent-review-lock/7/${head_a}/1 owner=claude-run1 provider=codex" 7 "$head_a" codex claude-run1
acq "another instance inside the lease stands down" 1 "LOCKED agent-review-lock/7/${head_a}/1 owner=claude-run1 provider=cr age=0s" 7 "$head_a" cr codex-run9
acq "another instance on ANOTHER provider stands down too (one request per head)" 1 "LOCKED" 7 "$head_a" bugbot codex-run9
REVIEW_LOCK_NOW=$((1000000 + 29 * 60)) acq "still locked one minute before the lease ends" 1 "LOCKED" 7 "$head_a" cr codex-run9
acq "the same head on another PR is a different key" 0 "ACQUIRED" 8 "$head_a" cr codex-run9
REVIEW_LOCK_NOW=$((1000000 + 30 * 60)) acq "an expired lock is taken over as the next generation" 0 "ACQUIRED agent-review-lock/7/${head_a}/2 owner=codex-run9 provider=cr takeover-after=1800s" 7 "$head_a" cr codex-run9
[ "$(lock_owner_of 7 "$head_a")" = codex-run9 ] || bad "takeover did not record the new owner"
[ "$(generations 7 "$head_a" | tr '\n' ' ')" = "1 2 " ] || bad "takeover rewrote generation 1 instead of creating generation 2"
acq "a shorter --lease-minutes is honoured" 1 "lease=60s" 7 "$head_a" cr claude-run1 --lease-minutes 1
REVIEW_LOCK_NOW=$((1000000 + 30 * 60 + 61)) acq "…and expires on it" 0 "ACQUIRED agent-review-lock/7/${head_a}/3" 7 "$head_a" cr claude-run1 --lease-minutes 1

echo "portfolio Bugbot eligibility:"
original_store=$store
store="$store/portfolio"
mkdir -p "$store/refs" "$store/objects" "$store/pulls"
export GH_STUB_STORE="$store"
bugbot_pr() {
  jq -n --arg login "$2" --arg kind "$3" --arg head "$4" '
    {state:"open",head:{sha:$head},base:{repo:{full_name:"devantler-tech/fixture"}},
     user:{login:$login,type:$kind}}' >"$store/pulls/$1"
}
bugbot() {
  local label="$1" rc="$2" want="$3" number="$4"
  expect "$label" "$rc" "$want" acquire --repo devantler-tech/fixture --pr "$number" \
    --head "$head_a" --provider bugbot --owner codex-test
}
bugbot_pr 70 devantler User "$head_a"
bugbot_pr 71 'botantler-1[bot]' Bot "$head_a"
bugbot_pr 72 external-contributor User "$head_a"
bugbot_pr 73 devantler User "$head_b"
bugbot_pr 74 devantler User "$head_a"
bugbot "the account can request Bugbot on its own PR" 0 ACQUIRED 70
bugbot "an App-authored PR is ineligible" 3 "accepts PRs authored by the Bugbot account" 71
bugbot "another user in the organization is also ineligible" 3 "accepts PRs authored by the Bugbot account" 72
bugbot "a moved head is unknown" 2 "current PR author" 73
GH_STUB_USER=another-user bugbot "a different caller is ineligible" 3 "must come from the Bugbot account" 74
GH_STUB_FAIL="GET user" bugbot "an unreadable identity is unknown" 2 "authenticated Bugbot account" 74
for pr in 71 72 73 74; do
  if has_lock "$pr" "$head_a"; then bad "Bugbot reserved a lock before eligibility was proven for #$pr"; fi
done
expect "Codex still locks an App-authored PR" 0 ACQUIRED acquire --repo devantler-tech/fixture \
  --pr 71 --head "$head_a" --provider codex --owner codex-test
store=$original_store
export GH_STUB_STORE="$store"

echo "provenance (monorepo#4264):"
[ "$(lock_lane_of 7 "$head_a")" = claude ] || bad "the lock object does not record the requesting lane"
acq "a fresh lock names its lane" 0 "ACQUIRED agent-review-lock/20/${head_a}/1 owner=codex-r1 provider=cr lane=codex" 20 "$head_a" cr codex-r1
[ "$(lock_lane_of 20 "$head_a")" = codex ] || bad "the codex lane was not recorded"
acq "a stand-down names the holder's lane, not the caller's" 1 "lease=1800s lane=codex" 20 "$head_a" cr claude-r2
acq "the holder's own retry reports its recorded lane" 0 "HELD agent-review-lock/20/${head_a}/1 owner=codex-r1 provider=cr lane=codex" 20 "$head_a" cr codex-r1
acq "the longest registered namespace wins over a shorter prefix" 0 "lane=cursor-cloud" 21 "$head_a" cr cursor-cloud-r1
acq "a token whose prefix only resembles a lane is unregistered" 0 "lane=unregistered" 22 "$head_a" cr claudex-r1
[ "$(lock_lane_of 22 "$head_a")" = unregistered ] || bad "a lookalike prefix was attributed to a lane"
acq "a token naming no lane still acquires, and says why" 0 "starts with no registered lane" 23 "$head_a" cr stale-run
[ "$(lock_lane_of 23 "$head_a")" = unregistered ] || bad "an unregistered owner was not recorded as unregistered"
AGENT_INSTANCES_FILE="$tmp/missing.json" acq "an unreadable registry records lane=unknown and still acquires" 0 "lane=unknown" 24 "$head_a" cr claude-r3
[ "$(lock_lane_of 24 "$head_a")" = unknown ] || bad "an unreadable registry was not recorded as unknown"
printf '{"instances":{"x":{"namespace":"Bad Lane"},"y":{"namespace":"claude"}}}' >"$tmp/malformed.json"
AGENT_INSTANCES_FILE="$tmp/malformed.json" acq "a malformed registry is unknown, never a partial match" 0 "lane=unknown" 25 "$head_a" cr claude-r4
printf '{"instances":{}}' >"$tmp/empty.json"
AGENT_INSTANCES_FILE="$tmp/empty.json" acq "an empty registry is unknown, never unregistered" 0 "lane=unknown" 26 "$head_a" cr claude-r5
rc=0 out="$(env -u AGENT_INSTANCES_FILE "$lock" acquire --repo o/r --pr 27 --head "$head_a" --provider cr --owner claude-r6 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [[ "$out" == *"lane=claude"* ]]; then
  echo "  ok   the default registry path resolves to the shipped registry"
else
  bad "the default registry did not resolve the claude lane (exit ${rc}): ${out}"
fi
old="$(printf 'agent-review-lock\nowner=codex-old\ncreated_epoch=1000000\nprovider=cr\n' | tee "$tmp/old.rec" | shasum | cut -c1-40)"
cp "$tmp/old.rec" "$store/objects/$old"
mkdir -p "$(lock_dir 28 "$head_a")"
printf '%s' "$old" >"$(lock_dir 28 "$head_a")/1"
acq "a lock written before the lane field reads as unrecorded" 1 "lane=unrecorded" 28 "$head_a" cr claude-r7
# shellcheck disable=SC2016 # the record must carry the literal text, never an expansion
bad_lane="$(printf 'agent-review-lock\nowner=codex-x\nlane=$(id)\ncreated_epoch=1000000\n' | tee "$tmp/bad.rec" | shasum | cut -c1-40)"
cp "$tmp/bad.rec" "$store/objects/$bad_lane"
mkdir -p "$(lock_dir 29 "$head_a")"
printf '%s' "$bad_lane" >"$(lock_dir 29 "$head_a")/1"
acq "a recorded lane outside the namespace shape is reported as invalid, never echoed" 1 "lane=invalid" 29 "$head_a" cr claude-r8
for n in 20 21 22 23 24 25 26 27 28 29; do rm -rf "$store/refs/agent-review-lock/$n"; done

echo "heads:"
acq "a new head is acquired independently" 0 "ACQUIRED agent-review-lock/7/${head_b}/1" 7 "$head_b" cr claude-run2
has_lock 7 "$head_a" || bad "acquiring a new head deleted the previous head's lock (a stale worker could delete a live one)"
acq "a stale worker on the previous head never touches the new head's lock" 1 "LOCKED" 7 "$head_a" cr stale-run
has_lock 7 "$head_b" || bad "a stale-head acquire removed the current head's lock"

echo "pagination:"
mkdir -p "$(lock_dir 12 "$head_a")"
for g in 1 2 3 4 5; do
  sha="$(printf 'old %s' "$g" | shasum | cut -c1-40)"
  printf 'agent-review-lock\nowner=old-%s\ncreated_epoch=1\n' "$g" >"$store/objects/$sha"
  printf '%s' "$sha" >"$(lock_dir 12 "$head_a")/$g"
done
GH_STUB_PAGE=2 acq "the generation scan reads every page, so a later page's newest lock is not missed" 0 "ACQUIRED agent-review-lock/12/${head_a}/6" 12 "$head_a" cr claude-run1

echo "race:"
race 8 "first-acquire race" 42 "$head_a" 1000000 racer
if [ "$winners" -eq 1 ] && [ "$losers" -eq 7 ] && [ "$(lock_owner_of 42 "$head_a")" = "$winner" ]; then
  echo "  ok   eight simultaneous acquires produce exactly one winner, and the lock names it"
else
  bad "race: winners=${winners} losers=${losers}"
fi
race 8 "takeover race" 42 "$head_a" $((1000000 + 31 * 60)) taker
if [ "$winners" -eq 1 ] && [ "$losers" -eq 7 ] && [ "$(lock_owner_of 42 "$head_a")" = "$winner" ] &&
  [ "$(generations 42 "$head_a" | tail -n 1)" = 2 ]; then
  echo "  ok   eight simultaneous takeovers of an expired lock produce exactly one winner, at generation 2"
else
  bad "takeover race: winners=${winners} losers=${losers}"
fi

echo "fail closed:"
GH_STUB_FAIL="POST repos/o/r/git/refs" acq "a non-422 create failure is UNKNOWN, never a win" 2 "could not create" 9 "$head_a" cr claude-run1
GH_STUB_FAIL="POST repos/o/r/git/tags" acq "a failed lock-object write is UNKNOWN" 2 "could not create the lock object" 9 "$head_a" cr claude-run1
GH_STUB_FAIL="GET repos/o/r/git/matching-refs/" acq "a failed generation scan is UNKNOWN" 2 "could not list" 7 "$head_b" cr codex-run3
GH_STUB_FAIL="GET repos/o/r/git/ref/" acq "an unreadable existing lock is UNKNOWN, never a loss or a win" 2 "could not read" 7 "$head_b" cr codex-run3
junk="$(printf 'no owner here' | shasum | cut -c1-40)"
printf 'no owner here' >"$store/objects/$junk"
mkdir -p "$(lock_dir 10 "$head_a")"
printf '%s' "$junk" >"$(lock_dir 10 "$head_a")/1"
acq "a lock with no owner is UNKNOWN, never taken over" 2 "carries no owner" 10 "$head_a" cr claude-run1
[ "$(generations 10 "$head_a" | tr '\n' ' ')" = "1 " ] || bad "a malformed lock was taken over"

echo "usage:"
acq "an abbreviated head is refused" 2 "full 40-character" 7 0123456 cr claude-run1
acq "an unknown provider is refused" 2 "--provider must be" 7 "$head_a" copilot claude-run1
acq "an owner with a slash is refused" 2 "--owner must match" 7 "$head_a" cr "claude/run1"
expect "a missing --owner says it is required and names the token form" 2 \
  "--owner is required: pass <lane>-<worktree slug>, such as claude-<slug> (#5081)" \
  acquire --repo o/r --pr 7 --head "$head_a" --provider cr
expect "a missing --repo is refused" 2 "--repo must be" acquire --pr 7 --head "$head_a" --provider cr --owner x
expect "sweep refuses acquire-only flags" 2 "sweep takes only" sweep --repo o/r --pr 7

echo "sweep:"
rm -rf "$store/refs/agent-review-lock/10" "$store/refs/agent-review-lock/12"
printf 'open:%s' "$head_b" >"$store/pulls/7"
printf 'closed:%s' "$head_a" >"$store/pulls/8"
printf 'closed:%s' "$head_a" >"$store/pulls/42"
# PR 7: head_a generations 1-3 are superseded, head_b/1 is live; PR 8: 1 closed; PR 42: 2 closed.
: >"$store/pull-reads"
expect "dry-run lists closed-PR and superseded-head locks and keeps the live head" 0 "kept=1 would-delete=6" sweep --repo o/r
[[ "$(sort -n "$store/pull-reads")" == $'7\n8\n42' ]] ||
  bad "dry-run did not read each pull request exactly once across interleaved lock refs"
has_lock 8 "$head_a" || bad "dry-run deleted a lock"
GH_STUB_PULL_HINT=7 expect "--apply preserves the current head even when gh prints a hint" \
  0 "kept=1 deleted=6" sweep --repo o/r --apply
! has_lock 8 "$head_a" || bad "--apply left a closed PR's lock"
! has_lock 7 "$head_a" || bad "--apply left a superseded head's lock"
has_lock 7 "$head_b" || bad "--apply deleted the live head's lock"
mkdir -p "$(lock_dir 11 "$head_a")"
printf x >"$(lock_dir 11 "$head_a")/1"
expect "an unreadable PR state is UNKNOWN, never swept" 2 "could not read PR #11" sweep --repo o/r --apply
has_lock 11 "$head_a" || bad "a lock with an unknown PR state was deleted"
printf 'open:truncated' >"$store/pulls/11"
expect "a malformed open PR head is UNKNOWN, never swept" 2 "invalid head SHA" sweep --repo o/r --apply
has_lock 11 "$head_a" || bad "a lock with an invalid PR head was deleted"

review_lock_test_finished=1
if [ "$fails" -gt 0 ]; then
  echo "review-request-lock.test: ${fails} failure(s)" >&2
  exit 1
fi
echo "review-request-lock.test: all passed"
