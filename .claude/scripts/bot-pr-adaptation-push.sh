#!/usr/bin/env bash
# bot-pr-adaptation-push.sh — fence a dependency bot's pull request, THEN push an agent's
# adaptation commit to it (monorepo#3885).
#
# WHY THIS EXISTS
#   A dependency bot's pull request merges by repository automation as soon as its checks pass.
#   That is right for a head the bot generated, and wrong for a head carrying an agent's commit,
#   which must be reviewed first. The merge policy therefore says: convert the pull request to a
#   draft, disable auto-merge and confirm both BEFORE the first adaptation push. Nothing enforced
#   that order. On 2026-10-06 a run pushed an adaptation to monorepo#3884 while auto-merge was
#   armed, and it merged on its checks alone about a minute after they went green.
#   This helper is the one way to push such a commit: the fence comes first, is read back, and
#   the push happens only when both states are confirmed at the head that was observed. Scheduled
#   kagent runs deliver through signed-commit.sh because they cannot push through Git (#4654).
#
# USAGE
#   bot-pr-adaptation-push.sh --repo <owner>/<repo> --pr <n> --repo-dir <checkout> --commit <sha>
#                             [--remote <name>]
#   bot-pr-adaptation-push.sh --repo <owner>/<repo> --pr <n> --repo-dir <checkout>
#                             --expected-head <sha> --headline <text> [--body-file <file>]
#                             [--delete <path>]... -- [<path>...]
#
#   --repo-dir  a local checkout of that repository holding the commit or the files to deliver
#   --commit    the FULL 40-character sha to push. It must descend from the pull request's current
#               head: the push is never forced, so a branch that moved is refused by the remote.
#   --expected-head  create a GitHub-signed commit from the named files at this exact PR head.
#                    Use the root of the local checkout at that head. Paths follow signed-commit.sh.
#   --remote    the checkout's Git remote (default origin). Its configured URL must name
#               <owner>/<repo> on github.com, or the pull request is left untouched. Rewrite
#               rules (insteadOf) are not followed: what proves delivery is the pull request
#               showing the commit as its head, which is required before PUSHED is said.
#
# OUTPUT (stdout)
#   FENCED <repo>#<n> draft=true auto_merge=none head=<sha> queue=none
#   PUSHED <repo>#<n> <commit> -> <branch>
#
# EXIT CODES
#   0  the pull request was fenced, both states were confirmed, and the pull request itself
#      shows the commit as its head, still as an open draft
#   1  refused, nothing pushed: not an open dependency-bot pull request from this repository, the
#      head moved, the commit does not descend from the head, or a state did not hold after the
#      fence was applied (each printed as REFUSED)
#   2  UNKNOWN: a usage error, a remote that is not the pull request's repository, a failed or
#      unreadable read, a failed fence step, a failed push, or any abort.
#      Never read 2 as fenced or as pushed. A pull request this helper already converted to a
#      draft stays a draft: that is the safe side, and the next call finds it fenced.
set -euo pipefail

prog=bot-pr-adaptation-push
# The verdict is recorded only by the three places that reach one, and the EXIT trap reports
# nothing else. An abort is therefore always UNKNOWN, whatever status it carried: an errexit
# abort exits 1, which would otherwise read as "refused, nothing pushed" even after the push
# (a closed reader failing the last line is enough), and bash 3.2 hands the trap a 0 after a
# `set -u` abort.
bot_pr_adaptation_push_verdict=''
# shellcheck disable=SC2329  # invoked by the EXIT trap below
on_exit() {
  if [ -z "$bot_pr_adaptation_push_verdict" ]; then
    printf '%s: aborted before finishing — UNKNOWN\n' "$prog" >&2 || true
    exit 2
  fi
  exit "$bot_pr_adaptation_push_verdict"
}
trap on_exit EXIT

unknown() {
  # Recorded BEFORE the message: with stderr closed the printf fails, and an errexit abort
  # here must still end as UNKNOWN.
  bot_pr_adaptation_push_verdict=2
  printf '%s: UNKNOWN — %s\n' "$prog" "$1" >&2 || true
  exit 2
}
refuse() {
  bot_pr_adaptation_push_verdict=1
  printf 'REFUSED %s\n' "$1" || bot_pr_adaptation_push_verdict=2
  exit "$bot_pr_adaptation_push_verdict"
}

repo='' pr='' repo_dir='' commit='' remote=origin expected_head='' headline=''
signed_options=()
while [ "$#" -gt 0 ]; do
  case "$1" in
  --repo | --pr | --repo-dir | --commit | --remote | --expected-head | --headline | --body-file | --delete)
    [ "$#" -ge 2 ] || unknown "$1 needs a value"
    case "$1" in
    --repo) repo=$2 ;;
    --pr) pr=$2 ;;
    --repo-dir) repo_dir=$2 ;;
    --commit) commit=$2 ;;
    --remote) remote=$2 ;;
    --expected-head) expected_head=$2 ;;
    --headline) headline=$2 ;;
    --body-file | --delete) signed_options+=("$1" "$2") ;;
    esac
    shift 2
    ;;
  --)
    shift
    break
    ;;
  *) unknown "unexpected argument: $1" ;;
  esac
done

[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || unknown "--repo must be <owner>/<repo>"
[[ "$pr" =~ ^[1-9][0-9]{0,8}$ ]] || unknown "--pr must be a pull request number"
[[ "$remote" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || unknown "--remote must be a remote name"
[ -n "$repo_dir" ] && [ -d "$repo_dir" ] || unknown "--repo-dir must be an existing checkout"
git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1 || unknown "not a git checkout: $repo_dir"
if [ -n "$expected_head" ]; then
  [ -z "$commit" ] || unknown "--commit and --expected-head are mutually exclusive"
  [[ "$expected_head" =~ ^[0-9a-f]{40}$ ]] || unknown "--expected-head must be a full 40-character lowercase sha"
  [ -n "$headline" ] || unknown "--headline is required with --expected-head"
  checkout_root=$(git -C "$repo_dir" rev-parse --show-toplevel) || unknown "could not read the checkout root"
  repo_dir=$(cd "$repo_dir" && pwd -P) || unknown "could not resolve the checkout directory"
  [ "$repo_dir" = "$checkout_root" ] || unknown "--repo-dir must be the checkout root for a signed adaptation"
  checkout_head=$(git -C "$repo_dir" rev-parse --verify HEAD) || unknown "could not read the checkout head"
  [ "$checkout_head" = "$expected_head" ] || refuse "the checkout is not at ${expected_head}"
else
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || unknown "--commit must be a full 40-character lowercase sha"
  [ -z "$headline" ] && [ -z "${signed_options[0]-}" ] && [ "$#" -eq 0 ] ||
    unknown "file changes and commit messages require --expected-head"
  git -C "$repo_dir" cat-file -e "${commit}^{commit}" 2>/dev/null ||
    unknown "commit ${commit} is not in ${repo_dir}"
fi

# The remote must BE the pull request's repository. Without this the fence goes on one
# repository and the commit to another: a second remote carrying the same branch name accepts
# the push, reads back as pushed, and the pull request never receives the commit. The URL is
# read as configured (the push URL when one is set), and only the GitHub spellings of
# <owner>/<repo> are accepted; anything else, a path or `.` included, is UNKNOWN.
# Every configured value is read: git pushes to ALL push URLs, so a second one would receive
# the commit unchecked. Exactly one is accepted.
remote_url=$(git -C "$repo_dir" config --get-all "remote.${remote}.pushurl" 2>/dev/null) ||
  remote_url=$(git -C "$repo_dir" config --get-all "remote.${remote}.url" 2>/dev/null) ||
  unknown "no remote named ${remote} in ${repo_dir}"
[ "$(printf '%s\n' "$remote_url" | grep -c .)" -eq 1 ] ||
  unknown "remote ${remote} has more than one URL; this helper pushes to exactly one"
remote_slug=''
case "$remote_url" in
https://github.com/*) remote_slug=${remote_url#https://github.com/} ;;
git@github.com:*) remote_slug=${remote_url#git@github.com:} ;;
ssh://git@github.com/*) remote_slug=${remote_url#ssh://git@github.com/} ;;
esac
remote_slug=${remote_slug%/}
remote_slug=${remote_slug%.git}
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
[ -n "$remote_slug" ] && [ "$(lower "$remote_slug")" = "$(lower "$repo")" ] ||
  unknown "remote ${remote} does not point at ${repo}"

# How long the pull request is given to show the pushed commit as its head (step 5).
HEAD_WAIT_SECONDS=${BOT_PR_ADAPTATION_PUSH_HEAD_WAIT_SECONDS:-3}
[[ "$HEAD_WAIT_SECONDS" =~ ^[0-9]{1,2}$ ]] ||
  unknown "BOT_PR_ADAPTATION_PUSH_HEAD_WAIT_SECONDS must be a number of seconds below 100"

# The exact identities whose pull requests repository automation merges unattended.
BOT_AUTHORS='app/renovate app/dependabot'
FIELDS=state,isDraft,author,headRefName,headRefOid,autoMergeRequest,isCrossRepository

# read_pr prints one validated line: <state> <isDraft> <auto> <cross> <head> <author> <branch>,
# where <auto> is `armed` or `none`. A read that fails, or that lacks any field, is UNKNOWN: a
# missing autoMergeRequest must never read as "not armed".
read_pr() {
  local json line
  json=$(gh pr view "$pr" --repo "$repo" --json "$FIELDS" 2>/dev/null) ||
    unknown "could not read ${repo}#${pr}"
  line=$(jq -r '
    select(type == "object"
      and (.state | type == "string")
      and (.isDraft | type == "boolean")
      and (.isCrossRepository | type == "boolean")
      and has("autoMergeRequest")
      and (.headRefOid | type == "string")
      and (.headRefName | type == "string")
      and (.author.login | type == "string"))
    | [.state, (.isDraft | tostring),
       (if .autoMergeRequest == null then "none" else "armed" end),
       (.isCrossRepository | tostring), .headRefOid, .author.login, .headRefName]
    | join(" ")' <<<"$json" 2>/dev/null) || unknown "unparseable read of ${repo}#${pr}"
  [ -n "$line" ] || unknown "incomplete read of ${repo}#${pr}"
  printf '%s' "$line"
}

parse_pr() {
  # The branch name is last and may not hold a space, so a seven-field line is the only shape.
  read -r pr_state pr_draft pr_auto pr_cross pr_head pr_author pr_branch pr_extra <<<"$1"
  [ -z "${pr_extra:-}" ] && [ -n "${pr_branch:-}" ] || unknown "unexpected read of ${repo}#${pr}"
  [[ "$pr_head" =~ ^[0-9a-f]{40}$ ]] || unknown "unexpected head sha for ${repo}#${pr}"
}

# 1. What is this pull request? Everything below is refused unless it is an open pull request
#    from one of the dependency bots, on a branch of this repository.
parse_pr "$(read_pr)"
[ "$pr_state" = OPEN ] || refuse "${repo}#${pr} is ${pr_state}, not open"
case " $BOT_AUTHORS " in
*" $pr_author "*) ;;
*) refuse "${repo}#${pr} is authored by ${pr_author}, not a dependency bot" ;;
esac
[ "$pr_cross" = false ] || refuse "${repo}#${pr} comes from a fork"
# The branch name is the bot's, so it is data: it reaches git only as a full ref, and only when
# it is made of ordinary ref characters.
[[ "$pr_branch" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] && [[ "$pr_branch" != *..* ]] ||
  refuse "${repo}#${pr} has a branch name this helper will not push to"
observed_head=$pr_head
branch=$pr_branch
if [ -n "$expected_head" ]; then
  [ "$expected_head" = "$observed_head" ] ||
    refuse "${repo}#${pr} is at ${observed_head}, not ${expected_head}"
else
  [ "$commit" != "$observed_head" ] || refuse "${commit} is already the head of ${repo}#${pr}"
  git -C "$repo_dir" cat-file -e "${observed_head}^{commit}" 2>/dev/null ||
    unknown "the head ${observed_head} is not in ${repo_dir}; fetch the branch first"
  git -C "$repo_dir" merge-base --is-ancestor "$observed_head" "$commit" 2>/dev/null ||
    refuse "${commit} does not descend from the head ${observed_head}"
fi

# 2. Fence it. Draft first: it is the durable half, because repository automation can re-arm
#    auto-merge after a push but never merges a draft.
if [ "$pr_draft" != true ]; then
  gh pr ready "$pr" --repo "$repo" --undo >/dev/null 2>&1 ||
    unknown "could not convert ${repo}#${pr} to a draft"
  # GitHub drops auto-merge by itself when a pull request becomes a draft, and then refuses the
  # disable below because nothing is armed (monorepo#3904, 2026-10-06). Read the armed state
  # again, so the disable is only attempted where it can succeed.
  if [ "$pr_auto" != none ]; then
    parse_pr "$(read_pr)"
  fi
fi
if [ "$pr_auto" != none ]; then
  gh pr merge "$pr" --repo "$repo" --disable-auto >/dev/null 2>&1 ||
    unknown "could not disable auto-merge on ${repo}#${pr}"
fi

# 3. Read both states back, whatever the first read said: a fence nobody confirmed is not one.
parse_pr "$(read_pr)"
[ "$pr_state" = OPEN ] || refuse "${repo}#${pr} is ${pr_state}, not open"
[ "$pr_draft" = true ] || refuse "${repo}#${pr} is still not a draft"
[ "$pr_auto" = none ] || refuse "${repo}#${pr} still has auto-merge armed"
[ "$pr_head" = "$observed_head" ] ||
  refuse "the head of ${repo}#${pr} moved from ${observed_head} to ${pr_head}; it stays fenced"
[ "$pr_branch" = "$branch" ] && [ "$pr_cross" = false ] ||
  refuse "the head branch of ${repo}#${pr} changed; it stays fenced"

# A draft can retain a merge-queue entry, which rejects repair pushes (monorepo#4205).
# gh pr view has no mergeQueueEntry field; read it explicitly and bind it to the same head.
# Leave queue administration to the caller: an absent or unreadable entry is never guessed.
# shellcheck disable=SC2016  # GraphQL variables are expanded by GitHub, not the shell.
queue_json=$(gh api graphql -f query='query($owner:String!,$name:String!,$number:Int!){
  repository(owner:$owner,name:$name){pullRequest(number:$number){headRefOid mergeQueueEntry{id}}}
}' -f owner="${repo%%/*}" -f name="${repo#*/}" -F number="$pr" 2>/dev/null) ||
  unknown "could not read the merge queue for ${repo}#${pr}; nothing pushed"
queue_line=$(jq -ers 'select(length == 1) | .[0] | select((.errors // []) == [])
  | .data.repository.pullRequest
  | select(type == "object" and (.headRefOid | type) == "string" and has("mergeQueueEntry")
    and (.mergeQueueEntry == null or
      ((.mergeQueueEntry | type) == "object" and (.mergeQueueEntry.id | type) == "string"
       and (.mergeQueueEntry.id | length) > 0)))
  | [.headRefOid, (if .mergeQueueEntry == null then "none" else "queued" end)] | @tsv' \
  <<<"$queue_json" 2>/dev/null) || unknown "incomplete merge queue read for ${repo}#${pr}; nothing pushed"
[ -n "$queue_line" ] || unknown "incomplete merge queue read for ${repo}#${pr}; nothing pushed"
IFS=$'\t' read -r queue_head queue_state <<<"$queue_line"
[[ "$queue_head" =~ ^[0-9a-f]{40}$ ]] || unknown "invalid head in merge queue read for ${repo}#${pr}"
[ "$queue_head" = "$observed_head" ] ||
  refuse "the head of ${repo}#${pr} moved during the merge queue read; it stays fenced"
[ "$queue_state" = none ] ||
  refuse "${repo}#${pr} is in the merge queue; dequeue it normally, then retry; it stays fenced"
printf 'FENCED %s#%s draft=true auto_merge=none head=%s queue=none\n' "$repo" "$pr" "$observed_head"

# 4. Pin the signed mutation to the observed head, or push a descendant without force.
if [ -n "$expected_head" ]; then
  script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
  commit=$("${script_dir}/signed-commit.sh" --repo "$repo" --branch "$branch" \
    --expected-head "$observed_head" --dir "$repo_dir" --headline "$headline" \
    ${signed_options[@]+"${signed_options[@]}"} -- "$@") ||
    unknown "signed commit did not complete; read the head of ${repo}#${pr} before retrying"
  [[ "$commit" =~ ^[0-9a-f]{40}$ && "$commit" != "$observed_head" ]] ||
    unknown "the signed writer did not return a new commit for ${repo}#${pr}"
else
  git -C "$repo_dir" push -- "$remote" "${commit}:refs/heads/${branch}" >/dev/null 2>&1 ||
    unknown "the push to ${branch} was rejected or failed; ${repo}#${pr} stays fenced"
  remote_head=$(git -C "$repo_dir" ls-remote -- "$remote" "refs/heads/${branch}" 2>/dev/null | awk 'NR == 1 { print $1 }') ||
    unknown "could not read ${branch} back after the push"
  [ "$remote_head" = "$commit" ] ||
    unknown "after the push ${branch} is at '${remote_head}', not ${commit}"
fi

# 5. The pull request itself must now show the commit as its head, still as an open draft.
#    The writer above proves only what reached the branch; this proves the commit
#    reached THIS pull request, and it is what automation reacts to. The head can trail the
#    push by a moment, so it is read again each second up to the wait, never assumed.
waited=0
while :; do
  parse_pr "$(read_pr)"
  [ "$pr_head" != "$commit" ] && [ "$waited" -lt "$HEAD_WAIT_SECONDS" ] || break
  sleep 1
  waited=$((waited + 1))
done
[ "$pr_head" = "$commit" ] ||
  unknown "${repo}#${pr} shows ${pr_head} as its head, not the pushed ${commit} — check it now"
[ "$pr_draft" = true ] && [ "$pr_state" = OPEN ] ||
  unknown "${repo}#${pr} is no longer an open draft after the push — check it now"
printf 'PUSHED %s#%s %s -> %s\n' "$repo" "$pr" "$commit" "$branch"
bot_pr_adaptation_push_verdict=0
exit 0
