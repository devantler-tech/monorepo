#!/usr/bin/env bash
# unsigned-push-guard.sh — refuse to push a branch that adds a commit with no signature.
#
# WHY THIS EXISTS (monorepo#3322)
#   Every recent unsigned lane commit that reached a merged pull request was traced to the
#   run that made it, and every one was self-inflicted: three were real commits made with
#   `-c commit.gpgsign=false` (the throwaway-fixture pattern, carried into a real worktree),
#   and one was written through the REST contents API. None was a session that lost its
#   signing configuration. unsigned-commit-report.sh sees these only after they merge; this
#   checks the commits a branch adds at the one moment the author can still fix them —
#   before they leave the machine. It sees only commits made locally: a commit written through
#   the contents API is created on GitHub and never passes through here, so that path still
#   relies on the contract rule alone.
#
# USAGE
#   unsigned-push-guard.sh <repo-dir> [<base>]
#     Checks every commit in <base>..HEAD. <base> defaults to the branch's upstream, else
#     origin's default branch, else origin/main. Run it immediately before `git push`.
#
# WHAT COUNTS
#   git's %G? letter for each commit, checked against the commit object itself:
#     N  and no gpgsig/gpgsig-sha256 header  -> finding (UNSIGNED)
#     N  but the object carries such a header -> passes, named UNVERIFIED. git also reports N
#                                               when it cannot run verification at all, e.g.
#                                               an SSH signature with no allowed-signers file
#                                               (monorepo#3502).
#     B  bad signature                        -> finding (BAD-SIG)
#     anything else                           -> a signature is present. `E` (cannot be checked
#                                               here, e.g. a missing public key) passes too.
#   A signature this host cannot check is not this guard's failure class; GitHub's own
#   verification is the authority for it.
#
# EXIT CODES
#   0  every commit in the range carries a signature (an empty range is stated, not assumed)
#   1  at least one commit has no signature or a bad one; each is named
#   2  UNKNOWN: usage error, unresolvable base, or a failed git read. Never read this as clean.
#
# FIXING A FINDING
#   The commit is still local, so re-sign it rather than pushing it:
#     git -C <repo-dir> rebase --exec 'git commit --amend --no-edit -S' <base>
#   and never pass `-c commit.gpgsign=false` to a commit on a real branch.

set -euo pipefail

PROG="$(basename "$0")"
unknown() {
  printf '%s: UNKNOWN — %s\n' "$PROG" "$*" >&2
  exit 2
}

[ $# -ge 1 ] && [ $# -le 2 ] || unknown "usage: $PROG <repo-dir> [<base>]"
repo="$1"
[ -d "$repo" ] || unknown "not a directory: $repo"
git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || unknown "not a git repository: $repo"

# The argument, else the branch's upstream, else origin's default branch, else origin/main.
base="${2:-$(git -C "$repo" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null ||
  git -C "$repo" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null ||
  echo origin/main)}"

git --no-replace-objects -C "$repo" rev-parse --verify --quiet "${base}^{commit}" >/dev/null ||
  unknown "base does not resolve to a commit: $base"

# Capture first and check the status: piping `git log` straight into the loop would take the
# loop's exit status, so a failed read would print nothing and look like an all-signed range.
if ! log="$(git --no-replace-objects -C "$repo" log --format='%H %G?' "${base}..HEAD")"; then
  unknown "git log failed for ${base}..HEAD"
fi

# Whether the commit object carries a signature header. Only the header block counts, so a
# message line that happens to start with "gpgsig " is not mistaken for one.
has_signature_header() {
  local object line
  object="$(git --no-replace-objects -C "$repo" cat-file commit "$1")" ||
    unknown "cannot read commit object $1"
  while IFS= read -r line; do
    [ -n "$line" ] || return 1
    case "$line" in
    'gpgsig '* | 'gpgsig-sha256 '*) return 0 ;;
    esac
  done <<EOF
$object
EOF
  return 1
}

examined=0
findings=0
unverified=0
while IFS=' ' read -r sha class; do
  [ -n "$sha" ] || continue
  examined=$((examined + 1))
  case "$class" in
  N)
    if has_signature_header "$sha"; then
      unverified=$((unverified + 1))
      printf 'UNVERIFIED %s\n' "$sha"
    else
      findings=$((findings + 1))
      printf 'UNSIGNED  %s\n' "$sha"
    fi
    ;;
  B)
    findings=$((findings + 1))
    printf 'BAD-SIG   %s\n' "$sha"
    ;;
  '') unknown "no signature class reported for $sha" ;;
  esac
done <<EOF
$log
EOF

printf '%s: examined=%d findings=%d unverified=%d range=%s..HEAD\n' \
  "$PROG" "$examined" "$findings" "$unverified" "$base"
[ "$findings" -eq 0 ]
