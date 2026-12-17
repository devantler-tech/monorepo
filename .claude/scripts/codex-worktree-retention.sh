#!/usr/bin/env bash
# Apply the agreed retention to the Codex desktop app's task worktrees.
#
# Why this exists: the Codex app gives every task a directory <CODEX_HOME>/worktrees/<id>/ and
# nothing ever removes one. They grew from 9.5 GB (390 directories) on 2026-10-12 to 21 GB (706)
# on 2026-10-19 and kept the agent host below its low-space threshold (monorepo#4136). The
# maintainer chose, on 2026-10-19, to let the clean-up helper delete Codex worktrees nobody has
# touched for more than 7 days, never one a process is using or one on an open pull request's
# branch (option A of monorepo#4329).
#
# The same rules now also run from the Codex lane itself, at the end of every Codex turn
# (codex-lane-cleanup-hook.sh, monorepo#2831). The scheduled Codex runs that used to sweep the lane
# at pre-flight stopped on 2026-12-05, and the Codex goal threads that replaced them leave 150 to
# 230 task folders a day, about 25 GiB, which filled the 460 GiB disk within a day of each manual
# rescue. At that rate a 7-day window cannot fit on the disk, so the lane passes a 24-hour one.
#
# Usage:
#   codex-worktree-retention.sh [dry-run|apply] [min_age]
#
# min_age is whole days (`7`) or whole hours (`24h`). Defaults: dry-run, 7 days. Anything below
# 24 hours is refused.
#
# Exit: 0 every task directory was judged; 2 a usage error, or a root, the open-file list, a
# checkout, the pull-request lookup or a configured archive folder that could not be used (logged
# as UNKNOWN -- what could not be judged is kept, and the summary is then partial, never clean).
#
# Environment (all optional):
#   CODEX_WORKTREE_RETENTION_HOME   the Codex home; default ${CODEX_HOME:-$HOME/.codex}
#   CODEX_WORKTREE_RETENTION_LSOF   the open-file lister; default lsof from PATH, then
#                                   /usr/sbin, /usr/bin, /bin
#   CODEX_WORKTREE_RETENTION_GH     the GitHub CLI used for the open pull-request check;
#                                   default gh from PATH, then /opt/homebrew/bin and /usr/local/bin
#                                   (a LaunchAgent's PATH holds neither, and the clean-up runs
#                                   from one)
#
# SAFETY -- this deletes, so every rule below fails closed. A task directory <id> directly below
# <home>/worktrees is removed only when ALL of these hold; anything that cannot be read is KEPT:
#   * It is a plain directory owned by this user, holds nothing owned by anyone else, and its name
#     has no line break. The worktrees root itself must not be a symbolic link.
#   * Nothing inside it (file, directory or link) was written within min_age.
#   * No process holds a file open, or has its working directory, at or below it. The open-file
#     list counts only when lsof exits 0 with a non-empty list.
#   * Every git checkout inside it (any `.git` at any depth, so populated submodules too)
#     had no change to its index, HEAD or HEAD reflog within min_age (a linked worktree keeps
#     them in its repository, outside the folder, where the age test above cannot see them),
#     has no uncommitted change (untracked files always counted, whatever the repository's
#     status.showUntrackedFiles says; Codex's own `.codex/` and `.agents/` tool folders aside), no
#     path marked assume-unchanged or skip-worktree (status cannot see edits to those), no
#     `git worktree lock`, no commit that no remote-tracking branch contains (for a clone whose
#     repository lives inside the folder: on ANY local branch or tag, and no stash), and is not
#     on a branch that is the head of an open pull request.
#   * Every repository kept in such a checkout's git folder (a submodule populated in a linked
#     worktree keeps its repository in <repository>/worktrees/<name>/modules, which the prune
#     below deletes) has no commit on any local branch or tag that no remote-tracking branch
#     contains, no stash, and no checkout outside the folder.
#   * Immediately before removal its age, ownership and open files are read again, after it is
#     renamed aside, so a write by its path after that check makes a new folder, which stays, and
#     a folder written meanwhile goes back to its name.
# After a removal, each git repository a removed checkout belonged to is pruned, so its worktree
# list stops naming the deleted folder. Nothing outside <home>/worktrees is touched.
#
# ARCHIVE -- only when CODEX_WORKTREE_RETENTION_ARCHIVE_DIR names a folder. A task folder kept only
# because it still holds work (uncommitted or unpushed work, a stash, paths hidden from status, a
# branch of a repository not on GitHub) or because git cannot read one of its checkouts is
# archived, verified, and then removed, when also (the maintainer's choice of 2026-12-16 on
# monorepo#2831, the rule of the two manual rescues):
#   * nothing in it, and no index, HEAD or HEAD reflog of its linked worktrees, changed within
#     3 days (or min_age, if longer); every keep rule above still holds;
#   * every `.git` file in it points inside it, at a linked worktree's registration folder
#     (<repository>/worktrees/<name>, not locked, not in use) or at a repository that is gone;
#   * no worktree outside it still depends on a repository inside it, or inside one of those
#     registration folders;
#   * a checkout git cannot read is not on the branch of an open pull request (its HEAD file is
#     read instead), and anything that leaves this unknown keeps the folder.
# The archive is <dir>/<UTC date>/<task>.tar.zst (another unused name if that is taken), holding
# the folder and the registration folders of its worktrees; each day's RESTORE.md says how to
# restore one without writing over a newer worktree. Each run writes its archive to a file only it
# created and links it to its name once verified, so it never removes or replaces another run's
# archive. A linked worktree's objects stay in its repository, so whatever it holds that no remote
# has is kept there under refs/codex-archive/<date>/<task>/<name>, and goes into the archive as a
# git bundle that restores into a clone of the remote, before the folder goes. The
# folder is removed only after the archive lists as many entries as were read, and after its age
# and open files are read again, the last time after it is renamed aside; a folder that changed
# goes back to its name and its archive is dropped. Each day's manifest.tsv records every archive.
# The archive folder must already exist (it is never created) and lie on another volume than the
# worktrees, since an archive on the same disk frees nothing. If it cannot be used, nothing is
# archived and the run is UNKNOWN.
#   CODEX_WORKTREE_RETENTION_ARCHIVE_DIR          the archive folder; unset: archive nothing
#   CODEX_WORKTREE_RETENTION_ZSTD                 zstd; default from PATH, then /opt/homebrew/bin
#                                                 and /usr/local/bin
#   CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME  1 allows an archive on the worktrees' volume
#                                                 (for the tests' fixtures only)
#   CODEX_WORKTREE_RETENTION_TEST_HOOK            run at a removal's exposed moments (tests only)
set -euo pipefail

MODE=${1:-dry-run}
MIN_AGE=${2:-7}
MIN_ALLOWED_MINUTES=1440

log() { printf 'codex-worktree-retention: %s\n' "$*"; }

case "$MODE" in
  dry-run | apply) ;;
  *)
    log "mode must be dry-run or apply, got ${MODE}" >&2
    exit 2
    ;;
esac
# A bare number is days, as it always was; a trailing h makes it hours.
age_unit=1440
age_number=$MIN_AGE
case "$MIN_AGE" in *h)
  age_unit=60
  age_number=${MIN_AGE%h}
  ;;
esac
case "$age_number" in
  '' | *[!0-9]*)
    log 'min_age must be whole days (7) or whole hours (24h)' >&2
    exit 2
    ;;
esac
if [ "${#age_number}" -gt 5 ]; then
  log "min_age is out of range: ${MIN_AGE}" >&2
  exit 2
fi
MIN_AGE_MINUTES=$((10#$age_number * age_unit))
if [ "$MIN_AGE_MINUTES" -lt "$MIN_ALLOWED_MINUTES" ]; then
  log "min_age must be at least 24 hours, got ${MIN_AGE}" >&2
  exit 2
fi
if [ "$age_unit" -eq 60 ]; then AGE_LABEL="$((10#$age_number))h"; else AGE_LABEL="$((10#$age_number))d"; fi
# A folder that still holds work waits at least 3 days before it is archived.
ARCHIVE_MINUTES=4320
ARCHIVE_LABEL=3d
if [ "$MIN_AGE_MINUTES" -gt "$ARCHIVE_MINUTES" ]; then
  ARCHIVE_MINUTES=$MIN_AGE_MINUTES
  ARCHIVE_LABEL=$AGE_LABEL
fi

work=$(mktemp -d) || { log 'UNKNOWN: cannot create a work directory' >&2; exit 2; }
retention_finished=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf -- "$work"
  if [ "$retention_finished" != 1 ] && [ "$status" != 2 ]; then
    log "UNKNOWN: aborted before finishing (status ${status})" >&2
    exit 2
  fi
}
trap on_exit EXIT

if [ -n "${CODEX_WORKTREE_RETENTION_HOME:-}" ]; then
  CODEX_HOME_DIR=$CODEX_WORKTREE_RETENTION_HOME
elif [ -n "${CODEX_HOME:-}" ]; then
  CODEX_HOME_DIR=$CODEX_HOME
elif [ -n "${HOME:-}" ]; then
  CODEX_HOME_DIR=$HOME/.codex
else
  log 'UNKNOWN: no Codex home is set (CODEX_WORKTREE_RETENTION_HOME, CODEX_HOME or HOME)'
  exit 2
fi
ME=$(id -u) || { log 'UNKNOWN: cannot read the current user id' >&2; exit 2; }
ROOT=$CODEX_HOME_DIR/worktrees

# "Absent" is believed only when the parent directory can be searched.
if [ ! -e "$ROOT" ] && [ ! -L "$ROOT" ]; then
  # The worktrees folder or the whole Codex home may be missing; judge from the nearest one that
  # should exist.
  root_parent=$CODEX_HOME_DIR
  if [ ! -e "$root_parent" ] && [ ! -L "$root_parent" ]; then root_parent=$(dirname -- "$root_parent"); fi
  if [ -d "$root_parent" ] && [ ! -L "$root_parent" ] && [ -x "$root_parent" ]; then
    log "no Codex worktrees at ${ROOT}; nothing to do"
    retention_finished=1
    exit 0
  fi
  log "UNKNOWN: ${ROOT} cannot be examined (its parent cannot be searched)"
  exit 2
fi
if [ -L "$ROOT" ] || [ ! -d "$ROOT" ]; then
  log "UNKNOWN: ${ROOT} is not a plain directory; refusing"
  exit 2
fi
# lsof names paths physically (on macOS /tmp is /private/tmp), so compare physical paths.
ROOT=$(cd -P -- "$ROOT" && pwd -P) || { log 'UNKNOWN: cannot resolve the worktrees root'; exit 2; }

resolve_lsof() {
  local candidate
  if [ -n "${CODEX_WORKTREE_RETENTION_LSOF:-}" ]; then
    [ -x "$CODEX_WORKTREE_RETENTION_LSOF" ] && { printf '%s' "$CODEX_WORKTREE_RETENTION_LSOF"; return 0; }
    return 1
  fi
  candidate=$(command -v lsof 2>/dev/null) && [ -x "$candidate" ] && { printf '%s' "$candidate"; return 0; }
  for candidate in /usr/sbin/lsof /usr/bin/lsof /bin/lsof; do
    [ -x "$candidate" ] && { printf '%s' "$candidate"; return 0; }
  done
  return 1
}

# open_snapshot <out> writes every path a process holds open (working directories included),
# lower-cased so a case-insensitive volume's other spelling still matches. Only a zero exit with
# a non-empty list counts: a partial enumeration can print paths and still fail.
open_snapshot() {
  [ -n "$LSOF" ] || return 1
  "$LSOF" -n -F n > "$1.raw" 2>/dev/null || return 1
  [ -s "$1.raw" ] || return 1
  sed -n 's/^n//p' "$1.raw" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sort -u > "$1" || return 1
  [ -s "$1" ]
}

# held <dir> <open> succeeds when the open-file list names <dir> or anything below it.
held() {
  LC_ALL=C awk -v d="$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')" '
    $0 == d || index($0, d "/") == 1 { found = 1; exit }
    END { exit found ? 0 : 1 }' "$2"
}

# fresh <dir> [minutes] succeeds when anything at or below <dir> was written within the age line
# (min_age, or the minutes given), and fails with status 2 when the tree could not be read
# completely (kept, never judged old).
fresh() {
  # A failed find (an unreadable subfolder) is not proof that nothing is recent.
  find "$1" -mmin -"${2:-$MIN_AGE_MINUTES}" -print > "$work/fresh" 2>/dev/null || return 2
  [ -s "$work/fresh" ]
}

# foreign <dir> succeeds when anything at or below <dir> is owned by another user, or fails with
# status 2 when that cannot be read.
foreign() {
  find "$1" ! -user "$ME" -print > "$work/foreign" 2>/dev/null || return 2
  [ -s "$work/foreign" ]
}

# repo_slug <checkout> prints owner/repo of the checkout's origin when it is on github.com.
repo_slug() {
  local url
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
  url=${url%.git}
  case "$url" in
    https://github.com/*/*) url=${url#https://github.com/} ;;
    git@github.com:*/*) url=${url#git@github.com:} ;;
    ssh://git@github.com/*/*) url=${url#ssh://git@github.com/} ;;
    *) return 1 ;;
  esac
  case "$url" in */*/* | *[!A-Za-z0-9._/-]*) return 1 ;; esac
  printf '%s' "$url"
}

# outside <path> <base> <task> succeeds when a checkout at <path> (relative to <base> when it is
# relative, as git writes it with worktree.useRelativePaths) may exist outside the task folder:
# it is there, or its absence cannot be shown. A repository it uses must then stay.
outside() {
  local p=$1
  case "$p" in /*) ;; *) p=$2/$p ;; esac
  if [ -e "$p" ]; then
    p=$(cd -P -- "$p" 2> /dev/null && pwd -P) || return 0
    case "$p/" in "$3"/*) return 1 ;; esac
    return 0
  fi
  if gone "$p"; then return 1; fi
  return 0
}

# registration_repos <registration folder> <task> judges every repository kept inside the
# registration folder of a linked worktree in the task folder: a submodule populated in a linked
# worktree keeps its repository there, and the prune at the end deletes that folder, with all of
# it, once the task folder is gone. So each must pass the rules of a repository that dies with the
# folder. It prints `hard <reason>` or `soft <reason>` as judge_checkout does, nothing when nothing
# there is at stake, and fails when one of them cannot be read.
registration_repos() {
  local reg=$1 task=$2 f r g line cw n rc soft=''
  [ -d "$reg/modules" ] || return 0
  find "$reg/modules" -name HEAD -type f -print0 > "$work/nested.nul" 2> /dev/null || return 1
  while IFS= read -r -d '' f; do
    r=${f%/HEAD}
    # A repository's own folder holds objects and refs; any other HEAD (in its logs, its refs or
    # its own worktrees' registrations) belongs to one.
    [ -d "$r/objects" ] && [ -d "$r/refs" ] || continue
    # Its checkouts: the main one, which core.worktree names relative to the repository, and its
    # linked ones. One outside the folder would lose its repository.
    rc=0
    cw=$(git --git-dir="$r" config --get core.worktree 2> /dev/null) || rc=$?
    [ "$rc" -le 1 ] || return 1
    if [ -n "$cw" ] && outside "$cw" "$r" "$task"; then printf 'hard repository of a worktree outside the folder'; return 0; fi
    for g in "$r"/worktrees/*/gitdir; do
      [ -f "$g" ] || continue
      line=$(sed -n '1p' "$g" 2> /dev/null) || return 1
      if outside "${line%/.git}" "${g%/gitdir}" "$task"; then printf 'hard repository of a worktree outside the folder'; return 0; fi
    done
    [ -z "$soft" ] || continue
    if git --git-dir="$r" rev-parse -q --verify refs/stash > /dev/null 2>&1; then soft='a stash'; continue; fi
    n=$(git --git-dir="$r" rev-list --count HEAD --branches --tags --not --remotes 2> /dev/null) || return 1
    case "$n" in '' | *[!0-9]*) return 1 ;; esac
    [ "$n" -eq 0 ] || soft="unpushed commits in the repository of submodule ${r#"$reg"/modules/}"
  done < "$work/nested.nul"
  [ -z "$soft" ] || printf 'soft %s' "$soft"
  return 0
}

# judge_checkout <checkout> <task dir> prints why the checkout must be kept: `hard <reason>` for a
# rule that always keeps it, `soft <reason>` for work only the archive may take, nothing when it
# is removable. It fails with 1 when git cannot read the checkout and with 3 when the open
# pull-request lookup cannot be made. Without an archive it stops at the first soft reason, as a
# soft reason keeps the folder anyway; with one it goes on to the open pull-request check.
judge_checkout() {
  local c=$1 task=$2 st flags gitdir common head branch ahead slug prs wts wl f recent nested soft=''
  gitdir=$(git -C "$c" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  common=$(git -C "$c" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  # A linked worktree someone protected with `git worktree lock`.
  if [ -e "$gitdir/locked" ]; then printf 'hard locked worktree'; return 0; fi
  # A commit, checkout or reset writes the index, HEAD or the HEAD reflog. A linked worktree
  # keeps them in its repository, outside the task folder, where the folder's own age test cannot
  # see them; a recent one means someone is still working here.
  for f in "$gitdir/index" "$gitdir/HEAD" "$gitdir/logs/HEAD"; do
    [ -e "$f" ] || continue
    recent=$(find "$f" -prune -mmin -"$MIN_AGE_MINUTES" -print 2>/dev/null) || return 1
    if [ -n "$recent" ]; then printf 'hard recent git activity'; return 0; fi
  done
  # --no-optional-locks: a plain status may rewrite the index, which would itself read as a recent
  # write and keep the worktree another min_age_days. --untracked-files=all overrides a
  # repository's status.showUntrackedFiles=no, which would otherwise hide authored files.
  st=$(git --no-optional-locks -C "$c" status --porcelain --untracked-files=all \
    --ignore-submodules=all 2>/dev/null) || return 1
  st=$(printf '%s\n' "$st" | { grep -v -E '^\?\? \.(codex|agents)/' || true; } | sed '/^$/d')
  [ -z "$st" ] || soft='uncommitted changes'
  if [ -n "$soft" ] && [ "$ARCHIVE" != 1 ]; then printf 'soft %s' "$soft"; return 0; fi
  # Status cannot see an edit to a path marked assume-unchanged (lower-case tag) or
  # skip-worktree (S), so any such path keeps the checkout.
  flags=$(git -C "$c" ls-files -v 2>/dev/null) || return 1
  if [ -z "$soft" ] && grep -q -E '^([a-z]|S) ' <<<"$flags"; then soft='paths hidden from status'; fi
  if [ -n "$soft" ] && [ "$ARCHIVE" != 1 ]; then printf 'soft %s' "$soft"; return 0; fi
  # A clone whose repository lives inside the task folder dies with it, so every local branch,
  # tag and stash must exist elsewhere. A linked worktree's repository survives the removal and
  # keeps its own refs, so only what its HEAD holds is at stake there, and in any repository kept
  # in its registration folder, which goes too.
  # HEAD on a branch with no commit yet (a `git init` with files only staged) names no commit, so
  # it is left out of the count: anything it could later hold is on that branch, which the clone's
  # --branches counts and a linked worktree's repository keeps. A detached HEAD that does not
  # resolve still fails.
  head=HEAD
  if ! git -C "$c" rev-parse -q --verify HEAD > /dev/null 2>&1 &&
    git -C "$c" symbolic-ref -q HEAD > /dev/null 2>&1; then
    head=''
  fi
  case "$common/" in
    "$task"/*)
      if [ -z "$soft" ] && git -C "$c" rev-parse -q --verify refs/stash > /dev/null 2>&1; then soft='a stash'; fi
      if [ -n "$soft" ] && [ "$ARCHIVE" != 1 ]; then printf 'soft %s' "$soft"; return 0; fi
      # A linked worktree elsewhere keeps its index, HEAD and objects in this repository, so
      # removing the clone would destroy it. A path spelled differently also keeps the folder.
      wts=$(git -C "$c" worktree list --porcelain 2>/dev/null) || return 1
      while IFS= read -r wl; do
        case "$wl" in
          "worktree $task"/*) ;;
          'worktree '*) printf 'hard repository of a worktree outside the folder'; return 0 ;;
        esac
      done <<<"$wts"
      ahead=$(git -C "$c" rev-list --count ${head:+"$head"} --branches --tags --not --remotes 2>/dev/null) || return 1
      ;;
    *) ahead=$(git -C "$c" rev-list --count ${head:+"$head"} --not --remotes 2>/dev/null) || return 1 ;;
  esac
  # Submodule repositories kept in this checkout's git folder go with the folder either way: inside
  # it, or in a registration folder the prune deletes.
  nested=$(registration_repos "$gitdir" "$task") || return 1
  case "$nested" in
    'hard '*) printf '%s' "$nested"; return 0 ;;
    'soft '*) [ -n "$soft" ] || soft=${nested#soft } ;;
  esac
  case "$ahead" in '' | *[!0-9]*) return 1 ;; esac
  if [ -z "$soft" ] && [ "$ahead" -gt 0 ]; then soft='unpushed commits'; fi
  if [ -n "$soft" ] && [ "$ARCHIVE" != 1 ]; then printf 'soft %s' "$soft"; return 0; fi
  # A detached checkout is on no branch, so no pull request can be open on it.
  if branch=$(git -C "$c" symbolic-ref -q --short HEAD 2>/dev/null); then
    if slug=$(repo_slug "$c"); then
      prs=$(pr_lookup "$slug" "$branch") || return 3
      if [ -n "$prs" ]; then printf '%s' "$prs"; return 0; fi
    elif [ -z "$soft" ]; then
      soft="branch ${branch} of a repository not on GitHub"
    fi
  fi
  [ -z "$soft" ] || printf 'soft %s' "$soft"
  return 0
}

# pr_lookup <owner/repo> <branch> prints `hard open pull request on <branch>` when a pull request
# from that branch is open, and fails when that cannot be read.
pr_lookup() {
  local prs
  [ -n "$GH" ] || return 1
  prs=$("$GH" pr list --repo "$1" --head "$2" --state open --json number --jq 'length' < /dev/null 2>/dev/null) || return 1
  case "$prs" in '' | *[!0-9]*) return 1 ;; esac
  [ "$prs" -eq 0 ] || printf 'hard open pull request on %s' "$2"
  return 0
}

# unreadable_pr <checkout> applies the open pull-request rule to a checkout git cannot read, which
# the archive may otherwise take. It reads the branch from the HEAD file itself and prints
# `hard open pull request on <branch>` when one is open; it prints nothing when none can be (the
# repository is gone, or HEAD is detached), and fails when that cannot be told, so the folder is
# kept: the archive saves the files, but not the keep rule.
unreadable_pr() {
  local c=$1 g line head branch slug
  if [ -d "$c/.git" ] && [ ! -L "$c/.git" ]; then
    g=$c/.git
  else
    line=$(sed -n '1p' "$c/.git" 2>/dev/null) || return 1
    case "$line" in 'gitdir: '?*) g=${line#gitdir: } ;; *) return 1 ;; esac
    case "$g" in /*) ;; *) g=$c/$g ;; esac
    if gone "$g"; then return 0; fi
  fi
  head=$(sed -n '1p' "$g/HEAD" 2>/dev/null) || return 1
  case "$head" in
    'ref: refs/heads/'?*) branch=${head#ref: refs/heads/} ;;
    *)
      # Detached only when it is a full object name (SHA-1 or SHA-256); anything else is unknown.
      case "${#head}" in 40 | 64) ;; *) return 1 ;; esac
      case "$head" in *[!0-9a-f]*) return 1 ;; esac
      return 0
      ;;
  esac
  slug=$(repo_slug "$c") || return 1
  pr_lookup "$slug" "$branch"
}

# gone <path> succeeds when <path> is really absent: its nearest existing parent is a folder this
# user can list, so the absence is not a refused read (macOS privacy protection refuses some
# volumes to some processes, which then cannot see what is there).
gone() {
  local p=$1
  if [ -e "$p" ] || [ -L "$p" ]; then return 1; fi
  while [ ! -e "$p" ] && [ ! -L "$p" ]; do p=$(dirname -- "$p"); done
  [ -d "$p" ] && ls -a -- "$p" > /dev/null 2>&1
}

# archive_check <task> prints why a folder that still holds work may not be archived (empty: it
# may), and writes to $work/archive-paths the folder followed by every registration folder of its
# linked worktrees that lives outside it. It fails when something cannot be read. It reads files,
# not git, so it also judges a checkout git can no longer read (the rule of the manual rescues).
archive_check() {
  local d=$1 f g a x line wt nested rc=0
  fresh "$d" "$ARCHIVE_MINUTES" || rc=$?
  if [ "$rc" -eq 0 ]; then printf 'written within %s' "$ARCHIVE_LABEL"; return 0; fi
  [ "$rc" -eq 1 ] || return 1
  find "$d" -name .git -type f -print0 > "$work/gitfiles.nul" 2>/dev/null || return 1
  : > "$work/admins"
  : > "$work/others"
  : > "$work/linked.nul"
  while IFS= read -r -d '' f; do
    line=$(sed -n '1p' "$f" 2>/dev/null) || return 1
    case "$line" in 'gitdir: '?*) g=${line#gitdir: } ;; *) printf 'a .git file that names no repository'; return 0 ;; esac
    case "$g" in /*) ;; *) g="$(dirname -- "$f")/$g" ;; esac
    if gone "$g"; then continue; fi # its repository is gone: nothing outside depends on it
    g=$(cd -P -- "$g" 2>/dev/null && pwd -P) || return 1
    case "$g/" in "$d"/*) continue ;; esac # archived with the folder
    # A linked worktree's registration folder is <repository>/worktrees/<name>.
    if [ "$(basename -- "$(dirname -- "$g")")" = worktrees ]; then
      printf '%s\n' "$g" >> "$work/admins"
      printf '%s\0%s\0' "$(dirname -- "$f")" "$g" >> "$work/linked.nul"
    else
      printf '%s\n' "$g" >> "$work/others"
    fi
  done < "$work/gitfiles.nul"
  # Any other outside repository must sit inside one of those registration folders (a submodule
  # of a linked worktree keeps its repository there); the manual rescues kept anything else.
  while IFS= read -r g; do
    nested=0
    while IFS= read -r a; do
      case "$g/" in "$a"/*) nested=1 ;; esac
    done < "$work/admins"
    if [ "$nested" -eq 0 ]; then printf 'a checkout whose repository %s is outside the folder' "$g"; return 0; fi
  done < "$work/others"
  printf '%s\n' "$d" > "$work/archive-paths"
  # A failed sort must not read as "no registration folders".
  LC_ALL=C sort -u "$work/admins" > "$work/admins.sorted" || return 1
  while IFS= read -r a; do
    if [ -e "$a/locked" ]; then printf 'locked worktree'; return 0; fi
    if held "$a" "$work/open"; then printf 'a process is using %s' "$a"; return 0; fi
    for x in "$a/index" "$a/HEAD" "$a/logs/HEAD"; do
      [ -e "$x" ] || continue
      line=$(find "$x" -prune -mmin -"$ARCHIVE_MINUTES" -print 2>/dev/null) || return 1
      if [ -n "$line" ]; then printf 'git activity within %s' "$ARCHIVE_LABEL"; return 0; fi
    done
    nested=0
    while IFS= read -r x; do
      case "$a/" in "$x"/*) nested=1 ;; esac
    done < "$work/archive-paths"
    [ "$nested" -eq 1 ] || printf '%s\n' "$a" >> "$work/archive-paths"
  done < "$work/admins.sorted"
  # A repository inside the folder, or inside a registration folder archived with it (a submodule
  # of a linked worktree keeps its repository there), whose linked worktree lives outside it would
  # lose its index, HEAD and objects. Relative to each folder, so the folder's own path, or a
  # registration's own gitdir file, never matches.
  while IFS= read -r a; do
    (cd -- "$a" && find . -path '*/worktrees/*/gitdir' -type f -print0) > "$work/dependents.nul" 2>/dev/null || return 1
    while IFS= read -r -d '' f; do
      f=$a/${f#./}
      line=$(sed -n '1p' "$f" 2>/dev/null) || return 1
      wt=${line%/.git}
      [ -n "$wt" ] || continue
      if outside "$wt" "$(dirname -- "$f")" "$d"; then printf 'repository of a worktree outside the folder'; return 0; fi
    done < "$work/dependents.nul"
  done < "$work/archive-paths"
  return 0
}

# test_hook <phase> <path> runs CODEX_WORKTREE_RETENTION_TEST_HOOK when it is set, so a test can
# write into a folder at the moment its removal is most exposed to a writer. Only the tests set
# it. It reads no stdin: the main loop's folder list is on stdin.
test_hook() {
  [ -z "${CODEX_WORKTREE_RETENTION_TEST_HOOK:-}" ] || "$CODEX_WORKTREE_RETENTION_TEST_HOOK" "$@" < /dev/null || :
}

# remove_tree <dir> deletes a judged folder. Go's module cache is read-only, which makes a plain
# rm fail half-way (the 2026-12-15 rescue met one), so a failed removal makes the rest writable
# and tries once more. Its caller judges the result by what is left.
remove_tree() {
  rm -rf -- "$1" 2>/dev/null && return 0
  chmod -R u+w -- "$1" 2>/dev/null || :
  rm -rf -- "$1" 2>/dev/null || :
}

# retire <dir> <minutes> removes a judged folder so that no write is lost between the last check
# and the removal (CodeRabbit on #5499). It first renames the folder aside, in its own parent:
# from then on no process reaches it by its old path, and a write by that path makes a new folder
# of that name, which stays. Then it reads open files (under either name), age (within <minutes>)
# and ownership once more, which sees any write made before the rename or through a file still
# open, and only then deletes it. A folder that changed goes back to its name.
# Status: 0 removed; 1 changed, back under its name; 2 not checked again (it could not be renamed
# or the open-file list could not be read), under its name; 3 changed and left renamed aside, as
# its name was taken; 4 the removal failed. On 3 and 4 it prints where the folder is.
retire() {
  local d=$1 minutes=$2 aside why='' rc=0 rc2=0
  aside="$(dirname -- "$d")/.retiring.${d##*/}.$$"
  # mv onto an existing directory would move the folder into it.
  if [ -e "$aside" ] || [ -L "$aside" ]; then return 2; fi
  mv -- "$d" "$aside" 2>/dev/null || return 2
  test_hook renamed "$aside" "$d"
  if ! open_snapshot "$work/open.retire"; then
    why=2
  elif held "$aside" "$work/open.retire" || held "$d" "$work/open.retire"; then
    why=1
  else
    fresh "$aside" "$minutes" || rc=$?
    foreign "$aside" || rc2=$?
    if [ "$rc" -ne 1 ] || [ "$rc2" -ne 1 ]; then why=1; fi
  fi
  if [ -n "$why" ]; then
    if [ ! -e "$d" ] && [ ! -L "$d" ] && mv -- "$aside" "$d" 2>/dev/null; then return "$why"; fi
    printf '%s' "$aside"
    return 3
  fi
  test_hook removing "$d"
  remove_tree "$aside"
  if [ -e "$aside" ] || [ -L "$aside" ]; then
    printf '%s' "$aside"
    return 4
  fi
  return 0
}

dir_kb() {
  local k
  k=$(du -sk -- "$1" 2>/dev/null | awk 'NR==1{print $1}') || return 1
  case "$k" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s' "$k"
}

LSOF=$(resolve_lsof) || LSOF=''
# The scheduled clean-up runs from a LaunchAgent, whose PATH holds no Homebrew folder; without gh
# every checkout on a branch stays UNKNOWN and is never reclaimed (monorepo#5197).
resolve_gh() {
  local candidate
  if [ -n "${CODEX_WORKTREE_RETENTION_GH:-}" ]; then
    [ -x "$CODEX_WORKTREE_RETENTION_GH" ] && { printf '%s' "$CODEX_WORKTREE_RETENTION_GH"; return 0; }
    return 1
  fi
  candidate=$(command -v gh 2>/dev/null) && [ -x "$candidate" ] && { printf '%s' "$candidate"; return 0; }
  for candidate in /opt/homebrew/bin/gh /usr/local/bin/gh; do
    [ -x "$candidate" ] && { printf '%s' "$candidate"; return 0; }
  done
  return 1
}
GH=$(resolve_gh) || GH=''

resolve_zstd() {
  local candidate
  if [ -n "${CODEX_WORKTREE_RETENTION_ZSTD:-}" ]; then
    [ -x "$CODEX_WORKTREE_RETENTION_ZSTD" ] && { printf '%s' "$CODEX_WORKTREE_RETENTION_ZSTD"; return 0; }
    return 1
  fi
  candidate=$(command -v zstd 2>/dev/null) && [ -x "$candidate" ] && { printf '%s' "$candidate"; return 0; }
  for candidate in /opt/homebrew/bin/zstd /usr/local/bin/zstd; do
    [ -x "$candidate" ] && { printf '%s' "$candidate"; return 0; }
  done
  return 1
}

# volume_of <path> prints the file system that holds <path>.
volume_of() {
  df -P -- "$1" 2>/dev/null | awk 'NR == 2 { print $1 }'
}

# archive_setup <dir> succeeds when <dir> can take archives; otherwise it sets archive_why.
ARCHIVE=0
ARCHIVE_ROOT=''
ARCHIVE_DAY=''
ZSTD=''
archive_why=''
archive_setup() {
  local dir=$1 vol_dir vol_root
  case "$dir" in /*) ;; *)
    archive_why="the archive folder ${dir} is not an absolute path"
    return 1
    ;;
  esac
  # Never created here: a missing folder is most likely an unmounted volume, and creating it
  # would put the archives on the very disk they are meant to free.
  if [ -L "$dir" ] || [ ! -d "$dir" ] || [ ! -w "$dir" ]; then
    archive_why="the archive folder ${dir} is not a writable folder (is its volume mounted?)"
    return 1
  fi
  vol_dir=$(volume_of "$dir")
  vol_root=$(volume_of "$ROOT")
  if [ -z "$vol_dir" ] || [ -z "$vol_root" ]; then
    archive_why="the volume of ${dir} or ${ROOT} could not be read"
    return 1
  fi
  if [ "$vol_dir" = "$vol_root" ] && [ "${CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME:-}" != 1 ]; then
    archive_why="the archive folder ${dir} is on the same volume as the worktrees, so archiving frees nothing"
    return 1
  fi
  ZSTD=$(resolve_zstd) || {
    archive_why='zstd could not be found'
    return 1
  }
  ARCHIVE_ROOT=$(cd -P -- "$dir" && pwd -P) || {
    archive_why="the archive folder ${dir} could not be resolved"
    return 1
  }
}

# place_new <file> <dest> puts the content of <file> at <dest> unless <dest> exists, and never
# replaces it: a copy beside <dest> is hard-linked to that name, which fails when it is taken.
place_new() {
  local tmp rc=0
  [ ! -e "$2" ] || return 0
  tmp=$(mktemp "${2%/*}/.${2##*/}.XXXXXX" 2> /dev/null) || return 1
  { cp -- "$1" "$tmp" && ln -- "$tmp" "$2" 2> /dev/null; } || [ -e "$2" ] || rc=1
  rm -f -- "$tmp"
  return "$rc"
}

# archive_day_ready makes today's archive folder with its manifest and restore note.
archive_day_ready() {
  local day
  [ -z "$ARCHIVE_DAY" ] || return 0
  day="${ARCHIVE_ROOT}/$(date -u +%Y-%m-%d)"
  if [ ! -d "$day" ]; then mkdir -m 700 -- "$day" 2>/dev/null || [ -d "$day" ] || return 1; fi
  [ -w "$day" ] || return 1
  # Both files are written whole to a file of this run's own and then linked into place: a link
  # never replaces a file, so a run that starts at the same time never truncates the other's rows.
  printf 'folder\tarchive\tarchived_paths\tsize_kb\tresult\tutc\tkept_refs\n' > "$work/manifest.head" || return 1
  place_new "$work/manifest.head" "$day/manifest.tsv" || return 1
  cat > "$work/restore.md" << 'EOF' || return 1
# Codex lane worktree archives

Each `.tar.zst` here holds one Codex task folder that `codex-worktree-retention.sh` archived and
then removed from the internal disk (monorepo#2831), together with the git registration folders of
its linked worktrees that lived outside it (`<git dir>/worktrees/<name>`). The folder still held
work that was not on a remote, or git could no longer read it, and nothing in it or in its git
state had changed for at least 3 days. `manifest.tsv` has one row per folder: the folder, the
archive, the paths archived, the size in KiB, the result, the time and the refs below.

A linked worktree's objects live in its repository, not in the folder. So what it held that no
remote has (its commits, and its staged and unstaged changes, as one commit) is saved twice:

- in that repository, under `refs/codex-archive/<date>/<task>/<name>`, where garbage collection
  cannot remove it. Delete that ref once the work is restored or no longer wanted;
- in the archive, as a git bundle under `.../codex-archive-bundles/<n>-<name>.bundle`, which needs
  only a clone of the remote: `git bundle list-heads <bundle>` names the ref, and
  `git -C <clone> fetch <bundle> '<ref>:<ref>'` brings the commit back.

Restore into an empty folder first, never straight over `/` (the archive stores absolute paths
without the leading `/`):

    mkdir <scratch> && zstd -dcq <archive>.tar.zst | tar -C <scratch> -xpf -

Move the task folder back to its path only if nothing is there. Move each registration folder back
to `<git dir>/worktrees/<name>` only if that path is free: git reuses the names of pruned
registrations, so another worktree may hold it now. If it is taken, use an unused name and point
the two ends at each other:

    printf 'gitdir: %s\n' <git dir>/worktrees/<new name> > <checkout>/.git
    printf '%s\n' <checkout>/.git > <git dir>/worktrees/<new name>/gitdir

If the restored HEAD no longer resolves, check out the `refs/codex-archive/...` commit instead.
Then `touch <folder>`: the files keep their old times, so without it the next clean-up would find
the folder idle and archive it again. Check each worktree with `git -C <checkout> status`.
EOF
  place_new "$work/restore.md" "$day/RESTORE.md" || return 1
  ARCHIVE_DAY=$day
}

# keep_commits <task> saves what each linked worktree of <task> holds that no remote has (its
# commits, and its staged and unstaged changes, as one commit), because those objects live in the
# worktree's repository and not in the folder. It saves them twice: under
# refs/codex-archive/<UTC date>/<task>/<registration name> in that repository, where git's garbage
# collection cannot remove them once the registration is pruned, and as a git bundle in
# $work/codex-archive-bundles, which goes into the archive and restores into any clone of the
# remote without that repository. It writes the refs to $work/keep-refs and fails when one could
# not be saved. It changes no worktree's index: `git stash create` works on a copy. A ref an
# attempt made stays if the attempt then fails; it only keeps objects alive.
keep_commits() {
  local d=$1 c a keep ahead ref old when bundle heads n=0
  : > "$work/keep-refs" || return 1
  rm -rf -- "$work/codex-archive-bundles" && mkdir -- "$work/codex-archive-bundles" || return 1
  while IFS= read -r -d '' c && IFS= read -r -d '' a; do
    # Only registrations archived with the folder (one inside another is archived with it).
    grep -qxF -- "$a" <(sed '1d' "$work/archive-paths") || continue
    git --git-dir="$a" rev-parse -q --verify HEAD > /dev/null 2>&1 || return 1
    keep=''
    if [ -e "$a/index" ]; then
      cp -p -- "$a/index" "$work/index.copy" || return 1
      # `git stash create` makes the commit of the changes without touching the stash list. Dated
      # like HEAD, the same state always gives the same commit, so a second attempt finds its ref.
      # When there are no changes it prints nothing, and older git (Apple's among them) also exits
      # 1, so an empty answer counts only once a diff against HEAD confirms there is nothing to
      # keep but HEAD.
      when=$(git --git-dir="$a" log -1 --format=%cd --date=raw HEAD 2> /dev/null) || return 1
      keep=$(GIT_INDEX_FILE="$work/index.copy" GIT_AUTHOR_DATE="$when" GIT_COMMITTER_DATE="$when" \
        git -C "$c" stash create < /dev/null 2> /dev/null) || keep=''
      if [ -z "$keep" ]; then
        GIT_INDEX_FILE="$work/index.copy" git --no-optional-locks -C "$c" diff --quiet HEAD \
          < /dev/null > /dev/null 2>&1 || return 1
      fi
    fi
    [ -n "$keep" ] || keep=$(git --git-dir="$a" rev-parse --verify HEAD 2> /dev/null) || return 1
    ahead=$(git --git-dir="$a" rev-list -n 1 "$keep" --not --remotes 2> /dev/null) || return 1
    [ -n "$ahead" ] || continue
    ref="refs/codex-archive/${ARCHIVE_DAY##*/}/${d##*/}/${a##*/}"
    git check-ref-format "$ref" || return 1
    if ! git --git-dir="$a" update-ref "$ref" "$keep" '' 2> /dev/null; then
      old=$(git --git-dir="$a" rev-parse -q --verify "$ref" 2> /dev/null) || return 1
      [ "$old" = "$keep" ] || return 1
    fi
    printf '%s\n' "$ref" >> "$work/keep-refs" || return 1
    # A bundle names its commits by a ref, never by a bare commit; it holds only what no
    # remote-tracking branch has, so it restores into a fresh clone of the remote.
    n=$((n + 1))
    bundle="$work/codex-archive-bundles/${n}-${a##*/}.bundle"
    git --git-dir="$a" bundle create "$bundle" "$ref" --not --remotes < /dev/null > /dev/null 2>&1 || return 1
    heads=$(git bundle list-heads "$bundle" 2> /dev/null) || return 1
    grep -qxF -- "${keep} ${ref}" <<< "$heads" || return 1
  done < "$work/linked.nul"
}

# manifest_row <folder> <archive> <size kb> <result> <refs> appends a row to the day's manifest,
# with the archived paths of the caller's `paths`. A row that cannot be written leaves the run
# UNKNOWN, and the log names the archive and refs instead.
manifest_row() {
  if ! printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$(IFS=';' && printf '%s' "${paths[*]}")" "$3" "$4" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$5" 2> /dev/null >> "${ARCHIVE_DAY}/manifest.tsv"; then
    log "UNKNOWN: the manifest of ${ARCHIVE_DAY} has no row for ${1} (archive ${2}, refs ${5:-none})"
    unknown=$((unknown + 1))
  fi
}

# archive_folder <task> <why> archives a folder that is kept only because it holds work (<why>),
# verifies the archive, and removes the folder; or keeps it and says why.
archive_folder() {
  local d=$1 why=$2 blocker rc=0 rc2=0 kb name arc tmp refs bundles n_src n_arc a result left
  local -a paths=()
  blocker=$(archive_check "$d") || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "UNKNOWN: ${d} holds work (${why}) and could not be checked for archiving; kept"
    unknown=$((unknown + 1))
    return 0
  fi
  if [ -n "$blocker" ]; then
    log "kept ${d}: ${why} (not archived: ${blocker})"
    kept_work=$((kept_work + 1))
    return 0
  fi
  kb=$(dir_kb "$d") || {
    log "UNKNOWN: the size of ${d} could not be read; kept"
    unknown=$((unknown + 1))
    return 0
  }
  if [ "$MODE" != apply ]; then
    log "would archive ${d} (${why}; ~$((kb / 1024)) MB)"
    archived=$((archived + 1))
    kb_total=$((kb_total + kb))
    return 0
  fi
  if ! archive_day_ready; then
    log "UNKNOWN: today's archive folder under ${ARCHIVE_ROOT} could not be made; ${d} kept"
    unknown=$((unknown + 1))
    return 0
  fi
  while IFS= read -r a; do paths+=("$a"); done < "$work/archive-paths"
  name=${d##*/}
  # Save the linked worktrees' local commits first, so that their bundles go into the archive.
  if ! keep_commits "$d"; then
    log "UNKNOWN: the local commits of a linked worktree in ${d} could not be saved; kept"
    unknown=$((unknown + 1))
    return 0
  fi
  refs=$(paste -s -d ';' "$work/keep-refs")
  bundles=''
  [ ! -s "$work/keep-refs" ] || bundles=$work/codex-archive-bundles
  # Each run writes to a file only it created, so a failure here never removes another run's
  # archive; it is published under a new name only once verified.
  tmp=$(mktemp "${ARCHIVE_DAY}/.${name}.XXXXXX" 2>/dev/null) || {
    log "UNKNOWN: no archive file could be made under ${ARCHIVE_DAY}; ${d} kept"
    unknown=$((unknown + 1))
    return 0
  }
  # tar stores the paths without their leading slash; RESTORE.md restores them into an empty folder.
  {
    for a in "${paths[@]}"; do printf '%s\n' "${a#/}"; done
    [ -z "$bundles" ] || printf '%s\n' "${bundles#/}"
  } > "$work/archive-list"
  result=''
  if ! (umask 077 && cd / && tar -cf - -T "$work/archive-list" | "$ZSTD" -q -f -o "$tmp") < /dev/null > /dev/null 2>&1; then
    result='archive failed'
  elif ! n_src=$(find "${paths[@]}" ${bundles:+"$bundles"} -print 2>/dev/null | wc -l | tr -d ' '); then
    result='the archived paths could not be counted'
  elif ! "$ZSTD" -tq -- "$tmp" < /dev/null > /dev/null 2>&1; then
    result='the archive failed its integrity test'
  # tar may stop at the end-of-archive marker before the padding after it, so cat reads the rest:
  # zstd must never die of a closed pipe, which would fail a good archive.
  elif ! "$ZSTD" -dcq -- "$tmp" < /dev/null 2> /dev/null | { tar -tf - 2> /dev/null && cat > /dev/null; } > "$work/archive-listing"; then
    result="the archive could not be read back (zstd, tar: ${PIPESTATUS[*]})"
  elif ! n_arc=$(wc -l < "$work/archive-listing" | tr -d ' '); then
    result='the archive listing could not be counted'
  elif [ "$n_src" != "$n_arc" ] || [ "$n_arc" -eq 0 ]; then
    result="the archive lists ${n_arc} entries, not ${n_src}"
  fi
  if [ -n "$result" ]; then
    rm -f -- "$tmp"
    log "UNKNOWN: ${d} holds work (${why}) and was not archived: ${result}; kept"
    unknown=$((unknown + 1))
    return 0
  fi
  # Read age, ownership and open files again: the folder must not have changed while it was
  # archived.
  if ! open_snapshot "$work/open"; then
    rm -f -- "$tmp"
    log "UNKNOWN: the open-file list could not be read again; ${d} kept"
    unknown=$((unknown + 1))
    return 0
  fi
  if [ ! -e "$d" ] && [ ! -L "$d" ]; then
    rm -f -- "$tmp"
    log "${d} was removed by another run while it was archived"
    return 0
  fi
  rc=0
  blocker=$(archive_check "$d") || rc=$?
  rc2=0
  foreign "$d" || rc2=$?
  if [ "$rc" -ne 0 ] || [ -n "$blocker" ] || [ "$rc2" -ne 1 ] || [ -L "$d" ] || held "$d" "$work/open" ||
    ! cmp -s "$work/archive-paths" <(printf '%s\n' "${paths[@]}"); then
    rm -f -- "$tmp"
    log "kept ${d}: changed while it was archived"
    kept_work=$((kept_work + 1))
    return 0
  fi
  # A hard link never replaces an existing file, so no other archive is overwritten.
  arc="${ARCHIVE_DAY}/${name}.tar.zst"
  if ! ln -- "$tmp" "$arc" 2>/dev/null; then
    arc="${tmp%/*}/${name}.${tmp##*.}.tar.zst"
    ln -- "$tmp" "$arc" 2>/dev/null || arc=''
  fi
  rm -f -- "$tmp"
  if [ -z "$arc" ]; then
    log "UNKNOWN: the verified archive of ${d} could not be given a name under ${ARCHIVE_DAY}; kept"
    unknown=$((unknown + 1))
    return 0
  fi
  rc=0
  left=$(retire "$d" "$ARCHIVE_MINUTES") || rc=$?
  case "$rc" in
    0) ;;
    4)
      log "removal of ${d} failed after it was archived to ${arc}; what is left is in ${left}"
      failed=$((failed + 1))
      manifest_row "$d" "$arc" "$kb" 'PARTIAL:removal failed' "$refs"
      return 0
      ;;
    *)
      # The folder stays, so its archive is not needed.
      rm -f -- "$arc"
      case "$rc" in
        1) log "kept ${d}: changed as it was removed"; kept_work=$((kept_work + 1)) ;;
        2) log "UNKNOWN: ${d} could not be checked again before its removal; kept"; unknown=$((unknown + 1)) ;;
        *) log "UNKNOWN: ${d} changed as it was removed and its name was taken; kept as ${left}"; unknown=$((unknown + 1)) ;;
      esac
      return 0
      ;;
  esac
  log "archived ${d} (${why}; ~$((kb / 1024)) MB) to ${arc}, then removed it"
  manifest_row "$d" "$arc" "$kb" "REMOVED:entries=${n_arc}" "$refs"
  archived=$((archived + 1))
  kb_total=$((kb_total + kb))
  # Its checkouts' repositories, and those of its linked worktrees, are pruned below.
  cat "$work/these-repos" >> "$work/repos"
  for a in "${paths[@]:1}"; do printf '%s\n' "${a%/worktrees/*}" >> "$work/repos"; done
}

if [ -n "${CODEX_WORKTREE_RETENTION_ARCHIVE_DIR:-}" ]; then
  if archive_setup "$CODEX_WORKTREE_RETENTION_ARCHIVE_DIR"; then
    ARCHIVE=1
  else
    log "UNKNOWN: nothing is archived, so folders that hold work are kept: ${archive_why}"
  fi
fi

if ! open_snapshot "$work/open"; then
  log "UNKNOWN: the open-file list could not be read; nothing under ${ROOT} is removed"
  retention_finished=1
  exit 2
fi

if ! find "$ROOT" -mindepth 1 -maxdepth 1 -print0 > "$work/children.nul" 2>/dev/null; then
  log "UNKNOWN: ${ROOT} could not be listed; nothing removed"
  retention_finished=1
  exit 2
fi

unknown=0
[ -z "$archive_why" ] || unknown=1
examined=0
removed=0
archived=0
kept_young=0
kept_open=0
kept_work=0
failed=0
kb_total=0
: > "$work/repos"

while IFS= read -r -d '' d; do
  examined=$((examined + 1))
  case "$d" in *$'\n'*)
    log 'UNKNOWN: a task directory name holds a line break; kept'
    unknown=$((unknown + 1))
    continue
    ;;
  esac
  if [ -L "$d" ] || [ ! -d "$d" ]; then
    log "kept ${d}: not a plain directory"
    kept_work=$((kept_work + 1))
    continue
  fi
  rc=0
  fresh "$d" || rc=$?
  if [ "$rc" -eq 0 ]; then kept_young=$((kept_young + 1)); continue; fi
  if [ "$rc" -eq 2 ]; then
    log "UNKNOWN: ${d} could not be read completely; kept"
    unknown=$((unknown + 1))
    continue
  fi
  rc=0
  foreign "$d" || rc=$?
  if [ "$rc" -ne 1 ]; then
    if [ "$rc" -eq 0 ]; then
      log "kept ${d}: holds files owned by another user"
      kept_work=$((kept_work + 1))
    else
      log "UNKNOWN: ownership under ${d} could not be read; kept"
      unknown=$((unknown + 1))
    fi
    continue
  fi
  if held "$d" "$work/open"; then
    log "kept ${d}: a process is using it"
    kept_open=$((kept_open + 1))
    continue
  fi
  # Every checkout inside, at any depth, so populated submodules (some sit six levels down in a
  # monorepo worktree) are judged too.
  if ! find "$d" -name .git -prune -print0 > "$work/git.nul" 2>/dev/null; then
    log "UNKNOWN: checkouts under ${d} could not be listed; kept"
    unknown=$((unknown + 1))
    continue
  fi
  reason=''
  soft=''
  bad=0
  unreadable=0
  : > "$work/these-repos"
  while IFS= read -r -d '' g; do
    c=${g%/.git}
    rc=0
    why=$(judge_checkout "$c" "$d") || rc=$?
    # Git cannot read it: only the archive may take it, only if no other checkout keeps it, and
    # never while its branch is the head of an open pull request.
    if [ "$rc" -eq 1 ] && [ "$ARCHIVE" = 1 ]; then
      rc=0
      why=$(unreadable_pr "$c") || rc=3
      if [ "$rc" -eq 0 ] && [ -z "$why" ]; then unreadable=1; continue; fi
    fi
    if [ "$rc" -ne 0 ]; then bad=1; break; fi
    case "$why" in
      'hard '*) reason=${why#hard }; break ;;
      'soft '*)
        [ -n "$soft" ] || soft=${why#soft }
        [ "$ARCHIVE" = 1 ] || break
        ;;
    esac
    common=$(git -C "$c" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || {
      if [ "$ARCHIVE" = 1 ]; then unreadable=1; continue; fi
      bad=1
      break
    }
    printf '%s\n' "$common" >> "$work/these-repos"
  done < "$work/git.nul"
  if [ "$bad" -eq 1 ]; then
    log "UNKNOWN: a checkout under ${d} could not be judged; kept"
    unknown=$((unknown + 1))
    continue
  fi
  if [ -n "$reason" ]; then
    log "kept ${d}: ${reason}"
    kept_work=$((kept_work + 1))
    continue
  fi
  if [ -n "$soft" ] && [ "$ARCHIVE" != 1 ]; then
    log "kept ${d}: ${soft}"
    kept_work=$((kept_work + 1))
    continue
  fi
  if [ -n "$soft" ] || [ "$unreadable" -eq 1 ]; then
    archive_folder "$d" "${soft:-git cannot read a checkout in it}"
    continue
  fi
  kb=$(dir_kb "$d") || {
    log "UNKNOWN: the size of ${d} could not be read; kept"
    unknown=$((unknown + 1))
    continue
  }

  if [ "$MODE" != apply ]; then
    log "would remove ${d} (~$((kb / 1024)) MB)"
    removed=$((removed + 1))
    kb_total=$((kb_total + kb))
    continue
  fi

  # Read age, ownership and open files again immediately before the removal.
  if ! open_snapshot "$work/open.now"; then
    log "UNKNOWN: the open-file list could not be read again; ${d} and the rest are kept"
    unknown=$((unknown + 1))
    break
  fi
  fresh_rc=0
  fresh "$d" || fresh_rc=$?
  foreign_rc=0
  foreign "$d" || foreign_rc=$?
  if [ -L "$d" ] || held "$d" "$work/open.now" || [ "$fresh_rc" -ne 1 ] || [ "$foreign_rc" -ne 1 ]; then
    log "kept ${d}: changed since it was scanned"
    kept_work=$((kept_work + 1))
    continue
  fi
  rc=0
  left=$(retire "$d" "$MIN_AGE_MINUTES") || rc=$?
  case "$rc" in
    0)
      log "removed ${d} (~$((kb / 1024)) MB)"
      removed=$((removed + 1))
      kb_total=$((kb_total + kb))
      cat "$work/these-repos" >> "$work/repos"
      ;;
    1)
      log "kept ${d}: changed as it was removed"
      kept_work=$((kept_work + 1))
      ;;
    2)
      log "UNKNOWN: ${d} could not be checked again before its removal; kept"
      unknown=$((unknown + 1))
      ;;
    3)
      log "UNKNOWN: ${d} changed as it was removed and its name was taken; kept as ${left}"
      unknown=$((unknown + 1))
      ;;
    *)
      log "removal of ${d} failed; what is left is in ${left}"
      failed=$((failed + 1))
      ;;
  esac
done < "$work/children.nul"

# Prune each repository a removed checkout belonged to, so `git worktree list` stops naming it.
if [ -s "$work/repos" ]; then
  while IFS= read -r repo; do
    # A clone's repository lived inside the folder just removed; only a surviving one is pruned.
    [ -n "$repo" ] && [ -d "$repo" ] || continue
    git --git-dir="$repo" worktree prune 2>/dev/null ||
      log "note: could not prune the worktree list of ${repo}"
  done < <(LC_ALL=C sort -u "$work/repos")
fi

mb=$((kb_total / 1024))
kept=$((kept_young + kept_open + kept_work))
if [ "$MODE" = apply ]; then
  log "summary: age>${AGE_LABEL} examined=${examined} removed=${removed} archived=${archived} kept=${kept} (young=${kept_young} in_use=${kept_open} work=${kept_work}) failed=${failed} reclaimed=~${mb} MB"
else
  log "summary: age>${AGE_LABEL} examined=${examined} would remove=${removed} would archive=${archived} kept=${kept} (young=${kept_young} in_use=${kept_open} work=${kept_work}) would reclaim=~${mb} MB (dry-run: nothing deleted)"
fi
if [ "$failed" -gt 0 ]; then
  log "UNKNOWN: ${failed} removal(s) failed"
  unknown=$((unknown + 1))
fi
retention_finished=1
[ "$unknown" -eq 0 ] || exit 2
exit 0
