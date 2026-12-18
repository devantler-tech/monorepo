#!/usr/bin/env bash
# test-inputs: .github/workflows/relay-kagent-review.yaml .claude/scripts/review-request-comment.sh
# test-inputs: .claude/scripts/review-no-gate-guard.sh .claude/plugin-consumption/agent-instances.json
set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd)
scratch=$(mktemp -d)
finished=0
cleanup() {
  local status=$?
  rm -rf -- "$scratch"
  if [ "$finished" != 1 ] && [ "$status" -eq 0 ]; then
    printf 'review relay tests aborted before finishing\n' >&2
    status=1
  fi
  exit "$status"
}
trap cleanup EXIT

export FIXTURE="$scratch"
export GITHUB_REPOSITORY=devantler-tech/monorepo GITHUB_REF=refs/heads/main
export GITHUB_REF_PROTECTED=true GITHUB_EVENT_NAME=repository_dispatch GITHUB_RUN_ATTEMPT=1
export GITHUB_EVENT_PATH="$scratch/event.json" GH_TOKEN=fixture-reader
export KAGENT_REVIEW_WRITER=github_pat_synthetic_writer
export FIXTURE_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export PATH="$scratch:$PATH"

cat >"$scratch/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$1 $2 $3" = 'api --hostname github.com' ] || exit 80
shift 3
printf '%s\n' "$*" >>"$FIXTURE/calls"
case "$*" in
  'repos/devantler-tech/monorepo/issues/comments/900')
    [ "$GH_TOKEN" = fixture-reader ]
    cat "$FIXTURE/source-comment.json"
    ;;
  'graphql '*)
    [ "$GH_TOKEN" = fixture-reader ]
    [ ! -f "$FIXTURE/graphql-failure" ] || exit 78
    if [ -f "$FIXTURE/user-checked" ] && [ -f "$FIXTURE/rebind-failure" ]; then
      exit 78
    fi
    if [ -f "$FIXTURE/user-checked" ] && [ -f "$FIXTURE/rebind.json" ]; then
      cat "$FIXTURE/rebind.json"
    else
      cat "$FIXTURE/pull.json"
    fi
    ;;
  '--paginate --slurp repos/devantler-tech/monorepo/git/matching-refs/agent-review-lock/84/'*)
    [ "$GH_TOKEN" = fixture-reader ]
    jq -nc --arg head "$FIXTURE_HEAD" '[[{
      ref:("refs/agent-review-lock/84/" + $head + "/1"),
      object:{type:"tag",sha:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
    }]]'
    ;;
  'repos/devantler-tech/monorepo/git/tags/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb')
    [ "$GH_TOKEN" = fixture-reader ]
    [ ! -f "$FIXTURE/lock-read-failure" ] || exit 78
    cat "$FIXTURE/lock.json"
    ;;
  '--method GET --paginate --slurp repos/devantler-tech/monorepo/issues/84/comments -f per_page=100')
    [ "$GH_TOKEN" = fixture-reader ]
    cat "$FIXTURE/comments.json"
    ;;
  '--method GET --paginate --slurp repos/devantler-tech/monorepo/pulls/84/reviews -f per_page=100')
    [ "$GH_TOKEN" = fixture-reader ]
    cat "$FIXTURE/reviews.json"
    ;;
  user)
    [ "$GH_TOKEN" = github_pat_synthetic_writer ]
    : >"$FIXTURE/user-checked"
    cat "$FIXTURE/user.json"
    ;;
  '--method POST repos/devantler-tech/monorepo/issues/84/comments --input -')
    [ "$GH_TOKEN" = github_pat_synthetic_writer ]
    cat >"$FIXTURE/write.json"
    if [ -f "$FIXTURE/incomplete-delivery" ]; then
      printf '{"id":904}\n'
      exit 0
    fi
    jq -c '. + {id:904, issue_url:"https://api.github.com/repos/devantler-tech/monorepo/issues/84",
      user:{id:26203420,type:"User",login:"devantler"}}' "$FIXTURE/write.json"
    ;;
  *) exit 81 ;;
esac
STUB
chmod +x "$scratch/gh"

prepare() {
  local provider=$1 requester=$2 now ts body
  local sender_id=185060876
  [[ "$requester" == 'botantler-1[bot]' ]] || sender_id=296234498
  now=$(date -u +%s)
  ts=$(jq -nr --argjson t "$now" '$t | todateiso8601')
  if [[ "$provider" == codex ]]; then
    body=$(bash "$here/review-request-comment.sh" --provider codex --head "$FIXTURE_HEAD" --focus 'discard this focus')
  else
    body=$(bash "$here/review-request-comment.sh" --provider cr --head "$FIXTURE_HEAD")
  fi
  jq -nc --arg requester "$requester" --argjson id "$sender_id" '
    {action:"kagent-review-pilot",repository:{full_name:"devantler-tech/monorepo",
        id:786274843,private:false,archived:false,default_branch:"main"},
      sender:{login:$requester,id:$id,type:"Bot"},client_payload:{number:84,comment_id:900}}
  ' >"$GITHUB_EVENT_PATH"
  jq -c --arg body "$body" --arg ts "$ts" '
    {body:$body,id:.client_payload.comment_id,user:.sender,created_at:$ts,updated_at:$ts,
      issue_url:"https://api.github.com/repos/devantler-tech/monorepo/issues/84"}
  ' "$GITHUB_EVENT_PATH" >"$scratch/source-comment.json"
  jq -c '[[.]]' "$scratch/source-comment.json" >"$scratch/comments.json"
  printf '[[]]\n' >"$scratch/reviews.json"
  jq -nc --arg head "$FIXTURE_HEAD" --arg provider "$provider" '
    {data:{repository:{pullRequest:{
      state:"OPEN",isDraft:true,isCrossRepository:false,mergeStateStatus:"CLEAN",
      baseRefName:"main",headRefName:"kagent/fixture",headRefOid:$head,
      author:(if $provider == "cr" then {login:"devantler",__typename:"User"}
        else {login:"botantler-1",__typename:"Bot"} end),
      reviewThreads:{pageInfo:{hasNextPage:false},nodes:[]}
    }}}}' >"$scratch/pull.json"
  jq -nc --arg head "$FIXTURE_HEAD" --arg provider "$provider" --argjson now "$now" '
    {sha:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",tag:"agent-review-lock",
     object:{type:"commit",sha:$head},message:(
      ["agent-review-lock","owner=kagent-test","lane=kagent","created_epoch=\($now)",
       "pr=84","head=" + $head,"provider=" + $provider] | join("\n"))}
  ' >"$scratch/lock.json"
  printf '{"id":26203420,"type":"User","login":"devantler"}\n' >"$scratch/user.json"
  : >"$scratch/calls"
  rm -f -- "$scratch/write.json" "$scratch/user-checked" "$scratch/rebind.json" \
    "$scratch/graphql-failure" "$scratch/rebind-failure" "$scratch/lock-read-failure" "$scratch/incomplete-delivery"
}

reject() {
  local reason=$1
  bash "$here/relay-kagent-review.sh" >"$scratch/out" 2>&1
  grep -Fxq "Review relay skipped ($reason)." "$scratch/out" || {
    cat "$scratch/out" >&2
    exit 1
  }
  [ ! -e "$scratch/write.json" ]
}

expect_unknown() {
  local subject=$1 status=0
  bash "$here/relay-kagent-review.sh" >"$scratch/out" 2>&1 || status=$?
  if [ "$status" -ne 2 ] || ! grep -Fxq "Review relay could not verify $subject." "$scratch/out"; then
    cat "$scratch/out" >&2
    printf 'Expected UNKNOWN for %s, got exit %s\n' "$subject" "$status" >&2
    return 1
  fi
  [ ! -e "$scratch/write.json" ]
}

for provider in codex cr; do
  prepare "$provider" 'botantler-1[bot]'
  bash "$here/relay-kagent-review.sh"
  jq -er .body "$scratch/write.json" >"$scratch/emitted"
  bash "$here/review-request-comment.sh" --provider "$provider" --head "$FIXTURE_HEAD" --relay-source 900 >"$scratch/expected"
  printf '\n' >>"$scratch/expected"
  cmp -s "$scratch/emitted" "$scratch/expected"
done

prepare codex 'botantler-2[bot]'
bash "$here/relay-kagent-review.sh"
[ -s "$scratch/write.json" ]

prepare codex 'botantler-2[bot]'
jq '.sender.id = 185060876' "$GITHUB_EVENT_PATH" >"$scratch/changed"
mv "$scratch/changed" "$GITHUB_EVENT_PATH"
reject envelope
[ ! -s "$scratch/calls" ]

prepare codex 'botantler-1[bot]'
jq '.client_payload.number = "84"' "$GITHUB_EVENT_PATH" >"$scratch/changed"
mv "$scratch/changed" "$GITHUB_EVENT_PATH"
reject envelope
[ ! -s "$scratch/calls" ]

prepare codex 'botantler-1[bot]'
jq '.sender.id = 296234498 | .sender.login = "botantler-2[bot]"' "$GITHUB_EVENT_PATH" >"$scratch/changed"
mv "$scratch/changed" "$GITHUB_EVENT_PATH"
reject request

prepare codex 'botantler-1[bot]'
jq '.issue_url |= sub("/84$"; "/85")' "$scratch/source-comment.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/source-comment.json"
reject request

for response in '' '{"id":' '{"id":900}' '{"id":900,"body":null}'; do
  prepare codex 'botantler-1[bot]'
  printf '%s' "$response" >"$scratch/source-comment.json"
  expect_unknown request-comment
done

prepare codex 'botantler-1[bot]'
jq '.data.repository.pullRequest.headRefOid = "different"' "$scratch/pull.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/pull.json"
reject eligibility

prepare cr 'botantler-1[bot]'
jq '.data.repository.pullRequest.author = {login:"botantler-1",__typename:"Bot"}' "$scratch/pull.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/pull.json"
reject eligibility

prepare codex 'botantler-1[bot]'
jq '.message |= sub("lane=kagent";"lane=codex")' "$scratch/lock.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/lock.json"
reject lock-owner

prepare codex 'botantler-1[bot]'
jq '.message |= sub("created_epoch=[0-9]+";"created_epoch=1700000000")' "$scratch/lock.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/lock.json"
reject lock-expired

prepare codex 'botantler-1[bot]'
jq '.[0][0].updated_at |= (fromdateiso8601 + 1 | todateiso8601)' "$scratch/comments.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/comments.json"
reject changed-or-relayed

prepare codex 'botantler-1[bot]'
jq '.[0] += [{id:901}]' "$scratch/comments.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/comments.json"
expect_unknown comments

prepare codex 'botantler-1[bot]'
jq '.[0] += [(.[0][0] | .user = {id:26203420, login:"devantler", type:"User"} | .id = 901)]' \
  "$scratch/comments.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/comments.json"
reject changed-or-relayed

prepare codex 'botantler-1[bot]'
jq '.[0] += [(.[0][0] | .user = {id:26203420, login:"devantler", type:"User"} | .id = 899
  | .created_at |= (fromdateiso8601 - 120 | todateiso8601) | .updated_at = .created_at)]' \
  "$scratch/comments.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/comments.json"
bash "$here/relay-kagent-review.sh"
[ -s "$scratch/write.json" ]

prepare codex 'botantler-1[bot]'
relay_body=$(bash "$here/review-request-comment.sh" --provider codex --head "$FIXTURE_HEAD" --relay-source 900)
jq --arg body "$relay_body" '.[0] += [(.[0][0] | .user = {id:26203420, login:"devantler", type:"User"} | .id = 901
  | .body = $body | .created_at |= (fromdateiso8601 - 120 | todateiso8601) | .updated_at = .created_at)]' \
  "$scratch/comments.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/comments.json"
reject changed-or-relayed

prepare codex 'botantler-1[bot]'
jq --arg head "$FIXTURE_HEAD" '.[0] += [(.[0][0] | .id = 901
  | .user = {id:123456, login:"chatgpt-codex-connector[bot]", type:"Bot"}
  | .body = ("<!-- codex-pull-request-review-summary -->\n<!-- codex-review-state:v1 " +
    ({code_review:{commit_sha:$head,status:"running"}} | tojson) + " -->"))]' \
  "$scratch/comments.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/comments.json"
reject changed-or-relayed

prepare codex 'botantler-1[bot]'
KAGENT_REVIEW_WRITER='' reject writer-unavailable

prepare codex 'botantler-1[bot]'
jq '.data.repository.pullRequest.headRefOid = "newer"' "$scratch/pull.json" >"$scratch/rebind.json"
reject head-moved

prepare codex 'botantler-1[bot]'
: >"$scratch/lock-read-failure"
expect_unknown lock

prepare codex 'botantler-1[bot]'
jq 'del(.message)' "$scratch/lock.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/lock.json"
expect_unknown lock

prepare codex 'botantler-1[bot]'
jq '.message += "\nowner=second-owner"' "$scratch/lock.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/lock.json"
expect_unknown lock

for mutation in '.message |= sub("pr=84"; "pr=85")' \
  '.message |= sub("head=a+"; "head=" + ("d"*40))' \
  '.object.sha = ("d"*40)'; do
  prepare codex 'botantler-1[bot]'
  jq "$mutation" "$scratch/lock.json" >"$scratch/changed"
  mv "$scratch/changed" "$scratch/lock.json"
  expect_unknown lock
done

prepare codex 'botantler-1[bot]'
: >"$scratch/graphql-failure"
expect_unknown 'pull request eligibility'

prepare codex 'botantler-1[bot]'
jq 'del(.data.repository.pullRequest.reviewThreads.pageInfo)' "$scratch/pull.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/pull.json"
expect_unknown 'pull request eligibility'

prepare codex 'botantler-1[bot]'
: >"$scratch/rebind-failure"
expect_unknown 'pull request eligibility'

prepare codex 'botantler-1[bot]'
AGENT_INSTANCES_FILE="$scratch/missing-registry.json" expect_unknown 'review record'

prepare codex 'botantler-1[bot]'
jq -c --arg head "$FIXTURE_HEAD" '
  [[{id:901,user:{login:"chatgpt-codex-connector[bot]"},commit_id:$head,submitted_at:.created_at,
     state:"COMMENTED",body:""}]]
' "$scratch/source-comment.json" >"$scratch/reviews.json"
reject review-record

prepare codex 'botantler-1[bot]'
printf '[[{"id":901}]]\n' >"$scratch/reviews.json"
expect_unknown reviews

refuted_round() {
  prepare codex 'botantler-1[bot]'
  jq -c --arg head "$FIXTURE_HEAD" '
    [[{id:901,user:{login:"chatgpt-codex-connector[bot]"},commit_id:$head,
       submitted_at:(.created_at | fromdateiso8601 - 120 | todateiso8601),
       state:"COMMENTED",body:""}]]
  ' "$scratch/source-comment.json" >"$scratch/reviews.json"
  jq -c --arg head "$FIXTURE_HEAD" '
    .[0] += [(.[0][0] | .id = 902
      | .created_at |= (fromdateiso8601 - 60 | todateiso8601) | .updated_at = .created_at
      | .body = ("> 🤖 Generated by the Agentic Engineer\n<!-- review-refutation: \($head) provider=codex -->\n\n"
          + "The reported check already verifies the stated condition."))]
  ' "$scratch/comments.json" >"$scratch/changed"
  mv "$scratch/changed" "$scratch/comments.json"
}

refuted_round
bash "$here/relay-kagent-review.sh"
[ -s "$scratch/write.json" ]

refuted_round
jq '.[0][1].user = {id:123456,login:"unregistered",type:"User"}' "$scratch/comments.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/comments.json"
reject review-record

refuted_round
jq --slurpfile request "$scratch/source-comment.json" '.[0][0].submitted_at = $request[0].created_at' \
  "$scratch/reviews.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/reviews.json"
reject review-record

refuted_round
jq --arg sha "${FIXTURE_HEAD:0:10}" '.[0] += [(.[0][0] | .id = 903
  | .user = {id:123456,login:"chatgpt-codex-connector[bot]",type:"Bot"}
  | .created_at |= (fromdateiso8601 - 120 | todateiso8601) | .updated_at = .created_at
  | .body = ("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** \($sha)"))]' \
  "$scratch/comments.json" >"$scratch/changed"
mv "$scratch/changed" "$scratch/comments.json"
reject review-record

prepare codex 'botantler-1[bot]'
printf '{"id":26203421,"type":"User","login":"devantler"}\n' >"$scratch/user.json"
if bash "$here/relay-kagent-review.sh" >"$scratch/out" 2>&1; then
  exit 1
fi
grep -Fxq 'Review relay could not verify writer.' "$scratch/out"
[ ! -e "$scratch/write.json" ]

prepare codex 'botantler-1[bot]'
: >"$scratch/incomplete-delivery"
status=0
bash "$here/relay-kagent-review.sh" >"$scratch/out" 2>&1 || status=$?
[ "$status" -eq 2 ]
grep -Fxq 'Review relay could not verify delivery.' "$scratch/out"
jq -er '.body | contains("<!-- review-relay-source: 900 -->")' "$scratch/write.json" >/dev/null

printf 'review relay tests passed\n'
finished=1
