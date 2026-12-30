#!/usr/bin/env bash
# signed-commit.sh — commit files to a branch through GitHub, so that GitHub signs the commit.
#
# WHY THIS EXISTS (monorepo#5621)
#   A cluster run may not push commits with git: it has no signing key, and GitHub signs what an App
#   commits through its API. There was no shared script, so 38 of 48 Claude Engineer runs from 18 to
#   24 December 2026 wrote their own. Five of them read a file they could not find as a file to
#   delete. On 24 December one of those ran without its worktree and committed ten deletions.
#
# RULES
#   - Every named file must be a regular file under --dir, and no folder on its path may be a link. A
#     missing file or folder stops the script before it calls GitHub. Nothing is ever deleted because
#     it was not found.
#   - A deletion is named with --delete, and the file must be gone from --dir too. A file that is
#     still there means the caller's folder and the request disagree.
#   - The branch must be at --expected-head, so a branch that moved is refused by GitHub.
#   - GitHub's call cannot set the file mode. When a named file is executable on disk and is not on
#     the branch, a second signed commit sets the mode.
#
# USAGE
#   signed-commit.sh --repo <owner/repo> --branch <name> --expected-head <40-hex sha> --dir <folder>
#                    --headline <text> [--body-file <file>] [--create] [--delete <path>]...
#                    [--] [<path>...]
#
#   Paths are relative to --dir. --create first makes the branch at --expected-head, and is refused
#   when the branch exists. Prints the branch's new head on stdout.
#
# EXIT CODES
#   0  the commit is on the branch and its signature is valid
#   2  anything else: a usage error, a refused path, a failed call, or a commit whose signature is
#      not valid. When a call to GitHub failed, read the branch's head before trying again.
set -euo pipefail

tmp="$(mktemp -d)"
signed_commit_finished=0
cleanup() {
  local rc=$?
  rm -rf "$tmp"
  if [ "$signed_commit_finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "signed-commit: aborted before finishing; nothing is confirmed" >&2
    rc=2
  fi
  exit "$rc"
}
trap cleanup EXIT

die() {
  printf 'signed-commit: %s\n' "$1" >&2
  exit 2
}

repo='' branch='' head='' dir='' headline='' body_file='' create=0
: >"$tmp/files"
: >"$tmp/deletes"

# add_path <list> <path> — one path a line, so a line break in a path is refused with the other
# forms that could leave the folder.
add_path() {
  case "$2" in
  '' | /* | *//* | */ | . | .. | ./* | ../* | */./* | */../* | */. | */.. | .git | .git/*)
    die "not a plain path inside the folder: '$2'"
    ;;
  *$'\n'*) die "a path holds a line break" ;;
  esac
  printf '%s\n' "$2" >>"$tmp/$1"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
  --create)
    create=1
    shift
    continue
    ;;
  --repo | --branch | --expected-head | --dir | --headline | --body-file | --delete)
    [ "$#" -ge 2 ] || die "$1 needs a value"
    ;;
  --)
    shift
    break
    ;;
  -*) die "unknown option: $1" ;;
  *) break ;;
  esac
  case "$1" in
  --repo) repo=$2 ;;
  --branch) branch=$2 ;;
  --expected-head) head=$2 ;;
  --dir) dir=$2 ;;
  --headline) headline=$2 ;;
  --body-file) body_file=$2 ;;
  --delete) add_path deletes "$2" ;;
  esac
  shift 2
done
for path in "$@"; do add_path files "$path"; done

[[ "$repo" =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9._-]+$ ]] || die "--repo needs <owner>/<repo>"
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "--expected-head needs a full commit sha"
[ -n "$headline" ] || die "--headline needs a text"
git check-ref-format "refs/heads/$branch" 2>/dev/null || die "--branch is not a branch name: '$branch'"
[ -n "$dir" ] && [ -d "$dir" ] || die "the folder is not there: '$dir'"
if [ -n "$body_file" ]; then
  [ -f "$body_file" ] && [ -r "$body_file" ] || die "the body file cannot be read: '$body_file'"
else
  body_file="$tmp/body"
  : >"$body_file"
fi
[ -s "$tmp/files" ] || [ -s "$tmp/deletes" ] || die "name at least one file, or one --delete"
repeated=$(cat "$tmp/files" "$tmp/deletes" | LC_ALL=C sort | uniq -d) || die "the paths could not be compared"
[ -z "$repeated" ] || die "a path is named twice: $repeated"

# no_linked_parent <path> — a folder on the way that is a link leads out of --dir, and the file
# behind it would be published from there.
no_linked_parent() {
  local parent=$1
  while [[ "$parent" == */* ]]; do
    parent=${parent%/*}
    [ ! -L "$dir/$parent" ] || die "the path goes through a linked folder: '$1'"
  done
}

# Every path is checked before the first call to GitHub, so a bad one leaves nothing behind.
while IFS= read -r path; do
  no_linked_parent "$path"
  [ ! -L "$dir/$path" ] || die "a link cannot be committed this way: '$path'"
  [ -f "$dir/$path" ] && [ -r "$dir/$path" ] ||
    die "the file is not there: '$path'. To delete a file, name it with --delete"
done <"$tmp/files"
while IFS= read -r path; do
  no_linked_parent "$path"
  if [ -e "$dir/$path" ] || [ -L "$dir/$path" ]; then
    die "--delete names a file that is still there: '$path'"
  fi
done <"$tmp/deletes"

: >"$tmp/additions"
: >"$tmp/executable"
while IFS= read -r path; do
  base64 <"$dir/$path" | tr -d '\n' >"$tmp/base64" || die "the file could not be read: '$path'"
  jq -cn --arg path "$path" --rawfile contents "$tmp/base64" '{$path, $contents}' >>"$tmp/additions" ||
    die "the file could not be prepared: '$path'"
  if [ -x "$dir/$path" ]; then printf '%s\n' "$path" >>"$tmp/executable"; fi
done <"$tmp/files"
jq -Rn '[inputs | {path: .}]' <"$tmp/deletes" >"$tmp/deletions" || die "the deletions could not be prepared"
# The dollar names are GraphQL's and jq's own.
# shellcheck disable=SC2016
jq -n --arg repo "$repo" --arg branch "$branch" --arg head "$head" --arg headline "$headline" \
  --rawfile body "$body_file" --slurpfile additions "$tmp/additions" --slurpfile deletions "$tmp/deletions" '
  {query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid signature { isValid } } } }",
   variables: {input: {
     branch: {repositoryNameWithOwner: $repo, branchName: $branch},
     expectedHeadOid: $head,
     message: {headline: $headline, body: $body},
     fileChanges: {additions: $additions, deletions: $deletions[0]}}}}' >"$tmp/request" ||
  die "the request could not be prepared"

if [ "$create" = 1 ]; then
  gh api "repos/$repo/git/refs" -f ref="refs/heads/$branch" -f sha="$head" >/dev/null ||
    die "the branch could not be made. If it exists, leave --create out"
fi

answer=$(gh api graphql --input "$tmp/request" \
  --jq '.data.createCommitOnBranch.commit | "\(.oid) \(.signature.isValid)"') ||
  die "GitHub refused the commit, or did not answer. Read the head of '$branch' before trying again"
new=${answer%% *}
[[ "$new" =~ ^[0-9a-f]{40}$ ]] || die "GitHub's answer names no commit. Read the head of '$branch' before trying again"
[ "${answer#* }" = true ] || die "the signature of $new is not valid"

# ── the file mode ─────────────────────────────────────────────────────────────
: >"$tmp/tree"
while IFS= read -r path; do
  # shellcheck disable=SC2016 # GraphQL's own variables.
  entry=$(gh api graphql -f owner="${repo%%/*}" -f name="${repo#*/}" -f oid="$new" -f path="$path" -f query='
    query($owner: String!, $name: String!, $oid: GitObjectID!, $path: String!) {
      repository(owner: $owner, name: $name) { object(oid: $oid) { ... on Commit { file(path: $path) { oid mode } } } } }' \
    --jq '.data.repository.object.file | "\(.mode) \(.oid)"') ||
    die "$new is on the branch, but the mode of '$path' could not be read"
  # GitHub gives the mode as a decimal number: 33261 is 100755 and 33188 is 100644.
  case "$entry" in
  "33261 "*) continue ;;
  "33188 "*) ;;
  *) die "$new is on the branch, but '$path' has an unknown mode" ;;
  esac
  jq -cn --arg path "$path" --arg sha "${entry#* }" '{$path, $sha, mode: "100755", type: "blob"}' >>"$tmp/tree" ||
    die "$new is on the branch, but the mode of '$path' could not be prepared"
done <"$tmp/executable"

if [ -s "$tmp/tree" ]; then
  late="$new is on the branch, but the files are not executable yet"
  jq -n --arg base "$new" --slurpfile tree "$tmp/tree" '{base_tree: $base, $tree}' >"$tmp/request" || die "$late"
  tree=$(gh api "repos/$repo/git/trees" --input "$tmp/request" --jq .sha) || die "$late"
  # GitHub signs this commit for the App only when it names no author or committer.
  jq -n --arg message "$headline (file mode)" --arg tree "$tree" --arg parent "$new" \
    '{$message, $tree, parents: [$parent]}' >"$tmp/request" || die "$late"
  answer=$(gh api "repos/$repo/git/commits" --input "$tmp/request" --jq '"\(.sha) \(.verification.verified)"') || die "$late"
  mode_commit=${answer%% *}
  [[ "$mode_commit" =~ ^[0-9a-f]{40}$ ]] || die "$late"
  [ "${answer#* }" = true ] || die "$late: GitHub did not sign the second commit"
  gh api --method PATCH "repos/$repo/git/refs/heads/$branch" -f sha="$mode_commit" >/dev/null || die "$late"
  new=$mode_commit
fi

printf '%s\n' "$new"
signed_commit_finished=1
