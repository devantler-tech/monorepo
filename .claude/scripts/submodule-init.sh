#!/usr/bin/env bash
# Initialise submodules at their pinned commit AND keep per-session worktree isolation intact.
#
# Why this exists: `git submodule update --init <path>` writes a `core.worktree` key into the
# submodule's SHARED config. `core.worktree` is a per-worktree setting, so every worktree later
# created with `git worktree add` inherits it and resolves back into the main checkout — silently
# collapsing all parallel agent sessions into one physical tree. That is why the isolation fix never
# stays fixed: the init command re-breaks it.
#
# This script makes init + repair a single operation, then PROBES that isolation actually holds and
# fails closed if it does not.
#
# Usage:
#   .claude/scripts/submodule-init.sh <submodule-path> [<submodule-path>...]
#   .claude/scripts/submodule-init.sh --all           # init + repair + probe every submodule (first clone)
#   .claude/scripts/submodule-init.sh --check         # non-destructive probe of every initialised submodule:
#                                                     # 1 = one is not isolated, 2 = one could not be read
#   .claude/scripts/submodule-init.sh --advance <path>  # move a populated checkout to HEAD's recorded pin
#   .claude/scripts/submodule-init.sh --sync <from-sha>  # after detaching onto a PR head: bring every gitlink
#                                                       # that changed since <from-sha> onto HEAD's pin
#
# `--check` never modifies submodule content, tracked files, or other sessions' worktrees, but it is
# NOT strictly read-only: to prove isolation empirically it adds and then removes a throwaway,
# uniquely-named probe worktree (and removes ONLY its own admin entry — never a repository-wide
# `git worktree prune`, which would delete a sibling session's entry whenever that session's tree is
# momentarily unreadable). That empirical add/remove is the whole point — it catches a dangling
# `core.worktree` a config read alone would miss.
#
# `--advance` is the isolation-safe way to follow a pin bump after `git pull` on the superproject.
# Plain `git submodule update` (with or without `--init`) rewrites shared `core.worktree`; this mode
# checks out the recorded gitlink directly, then repair + probe. It refuses a dirty tree or a
# checkout that is ahead of the pin, so it cannot discard uncommitted or unpushed work. It does not
# move nested submodules; it validates every initialized nested checkout's pin, dirt, and isolation.
#
# A run that finds a checkout an earlier one did not finish, or one without an index, finishes it at the
# pinned commit. It overwrites nothing: files that are in the way are named, and the run is refused.
#
# In a linked worktree a fresh checkout borrows the main checkout's objects for that submodule
# instead of cloning them again (monorepo#3431; see `shared_object_store`). The main checkout's
# submodule repository is then set never to prune, and must not be deleted while a worktree that
# borrowed from it is still in use. SUBMODULE_INIT_NO_SHARED_STORE=1 forces a full private clone.
set -euo pipefail

# Exit codes follow the helper convention in `.claude/scripts/AGENTS.md` (monorepo#3627): `die` is a
# FINDING (exit 1) — this tree is wrong, so repair it; `unknown` is UNKNOWN (exit 2) — a usage error,
# an unreadable input or a failed read, so nothing was concluded and the caller should retry or look
# closer. Both refuse the tree: neither is ever a pass.
#
# The checks behind them (`probe`, `origin_is_own` and their helpers) return the same three values —
# 0 holds, 1 confirmed broken or wrong repository, 2 could not be read — so a probe that merely could
# not look is never reported as a defect to repair (monorepo#3725). Where several results combine, a
# confirmed finding outranks UNKNOWN.
die() {
  printf 'submodule-init: %s\n' "$1" >&2
  # As in a git hook. This script drops them for the submodule, but the caller's shell does not.
  local name unset=''
  for name in GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR; do
    [ -z "${!name:-}" ] || unset+=" -u $name"
  done
  [ -z "$unset" ] ||
    warn "this shell has git's own variables set: put 'env$unset' before a git command from this message"
  exit 1
}

unknown() {
  printf 'submodule-init: %s\n' "$1" >&2
  exit 2
}

warn() { printf 'submodule-init: %s\n' "$1" >&2; }

# Run a 0/1/2 check (`$3...`) and refuse on anything but 0: exit 1 with the finding text `$1`, or exit
# 2 with the UNKNOWN text `$2`.
require_check() {
  local finding=$1 unverified=$2 rc=0
  shift 2
  "$@" || rc=$?
  case "$rc" in
  0) ;;
  1) die "$finding" ;;
  *) unknown "$unverified" ;;
  esac
}

# Every git command here runs without the lock (descriptor 9, see `lock_submodule`): a process that git or a
# hook leaves in the background would otherwise keep it after this run has ended.
# In a subshell: bash 3.2 (macOS) hands a command that has its own `9>&-` a saved copy of the descriptor.
# Inherited variables like `GIT_INDEX_FILE` and `GIT_DIR`, as in a git hook, name the superproject's repository, so
# not the one of another folder. A call that sets one of them itself sets `keep_git_env` too.
keep_git_env=''
git() {
  (
    exec 9>&-
    case " ${1-} ${2-} " in *" -C "*) [ -n "$keep_git_env" ] || unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR ;; esac
    exec git "$@"
  )
}

# Run the command $@, which runs git, and keep the lock until it ends, also when only this script is killed: a
# retry must not start while git is still writing. For what writes or can take long. The `exit` keeps bash from replacing
# the subshell with git.
keep_lock() {
  (
    "$@"
    exit $?
  )
}

# The gitdir git is ACTUALLY using for this submodule.
module_dir() { git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null; }

# The tree this submodule is checked out in is simply its own absolute path. Do NOT derive it from
# `rev-parse --show-toplevel`: that is computed FROM `core.worktree`, so in the broken case it returns
# the checkout the stray value points at — and repair would then pin the collision back in.
module_tree() { (cd "$1" 2>/dev/null && pwd -P); }

# Do two paths name the SAME directory? Compare filesystem IDENTITY (device+inode, via `-ef`), never
# the spelling.
#
# Two independent reasons the spellings legitimately differ, and BOTH are load-bearing:
#
# 1. CASE, and this is shell-specific — measured, because the wrong shell hides it. Under **bash**
#    (this script's shebang, 3.2.57 on the host) `pwd -P` resolves symlinks but does NOT fold case:
#    `cd alpha/beta && pwd -P` prints the typed `alpha/beta`. Under **zsh** the same command prints
#    the on-disk `Alpha/Beta`. So on a case-insensitive volume (APFS, the host default) a worktree
#    recorded as `.Codex/…` stays `.Codex/…` here while git reports `.codex/…` — one inode, two
#    strings, and the old `[ "$got" != "$want" ]` fired. Traced live on `libraries/agent-plugins`:
#      got  = …/.codex/worktrees/agent-plugins-claude-desktop-83   (git, lowercase)
#      want = …/.Codex/worktrees/agent-plugins-claude-desktop-83   (bash pwd -P, case preserved)
#    Reproducing this in zsh shows both sides folded and NO mismatch — verify in bash, not the
#    interactive shell.
# 2. An unreadable worktree makes BOTH sides empty (`-d` passes, `cd` and `git -C` both fail), and
#    `[ "" = "" ]` is TRUE — so without the emptiness guard below this returns "same directory" and
#    `--check` reports an unverifiable worktree as isolated. That fail-open predates this helper.
#
# A false positive here is a safety regression, not just noise: it blocks edits to a safe tree AND
# trains the reader to discount the warning that flags a real collision. So fail CLOSED — an empty or
# non-existent path is never "the same directory".
same_dir() {
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 1
  [ "$1" = "$2" ] && return 0
  [ -e "$1" ] && [ -e "$2" ] && [ "$1" -ef "$2" ]
}

# Is $1 PROVABLY not a directory? `[ -d ]` is also false for a directory under an ancestor this user
# cannot search, so an absent path counts only when its nearest existing ancestor is a searchable
# directory — the one place a failed lookup means "no such entry" rather than "could not look" — or is not
# a directory at all. A dangling link counts only when its target does.
provably_not_dir() {
  local p=$1 depth=${2:-0} parent target
  [ -d "$p" ] && return 1
  # stat succeeded on something that is not a directory.
  [ -e "$p" ] && return 0
  if [ -L "$p" ]; then
    [ "$depth" -lt 40 ] || return 1
    # The `x` keeps a newline that ends the target.
    target=$(readlink -n "$p" && printf x) || return 1
    target=${target%x}
    case "$target" in
    /*) ;;
    *) case "$p" in */*) target="${p%/*}/$target" ;; esac ;;
    esac
    provably_not_dir "$target" "$((depth + 1))"
    return
  fi
  while :; do
    case "$p" in
    */*)
      parent=${p%/*}
      [ -n "$parent" ] || parent=/
      ;;
    *) parent=. ;;
    esac
    [ "$parent" != "$p" ] || return 1
    p=$parent
    if [ -e "$p" ]; then
      [ ! -d "$p" ] || [ -x "$p" ]
      return
    fi
    if [ -L "$p" ]; then
      provably_not_dir "$p" "$depth"
      return
    fi
  done
}

# An UNINITIALISED submodule is an empty directory. Distinguish that (legitimately skip) from a
# populated one (must be checked) — see `probe`, where conflating the two was a fail-open. Returns 2
# when the directory cannot be listed: an unreadable checkout is unexamined, never "empty", and
# `--check` used to skip one silently and pass (#3725).
is_populated() {
  local path=$1 entries
  if [ ! -d "$path" ]; then
    provably_not_dir "$path" && return 1
    return 2
  fi
  entries=$(ls -A "$path" 2>/dev/null) || return 2
  [ -n "$entries" ]
}

# Does git, run inside the submodule, agree that the submodule IS this directory? If a stray
# `core.worktree` points at another valid checkout — the exact collision this script exists to catch —
# git reports THAT checkout instead. Returning "not a submodule" there would silently drop it from
# `--check`; it must be reported as BROKEN (1). When either side cannot be read — the directory cannot
# be entered, or git cannot resolve a top level at all (a dangling `core.worktree`, an unreadable
# gitdir, a failed git) — nothing was compared, so that is UNKNOWN (2), never BROKEN (#3725).
resolves_to_itself() {
  local path=$1 abs top
  abs=$(module_tree "$path") || return 2
  [ -n "$abs" ] || return 2
  top=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null) || return 2
  [ -n "$top" ] || return 2
  top=$(cd "$top" 2>/dev/null && pwd -P) || return 2
  [ -n "$top" ] || return 2
  same_dir "$top" "$abs" || return 1
}

# Does this submodule's SHARED config (not a per-worktree `config.worktree`) set `core.worktree`? Every
# worktree created from that gitdir inherits it, so when a fresh probe worktree cannot be resolved, a
# shared value is the confirmed cause — the dangling form of the collision `repair` moves. Only a read
# that FINDS the key confirms it; a failed or empty read proves nothing.
shared_core_worktree() {
  local mdir
  mdir=$(module_dir "$1") || return 1
  [ -n "$mdir" ] || return 1
  git config -f "$mdir/config" --get-all core.worktree >/dev/null 2>&1
}

# Verify every EXISTING linked worktree of this submodule resolves to its OWN physical path. The main
# checkout and a freshly-created probe worktree passing does NOT prove a live session's worktree isn't
# colliding: an interrupted repair or a worktree created against a stray shared `core.worktree` can
# leave one `$gitdir/worktrees/*` entry pinned at the shared checkout, and that session keeps colliding
# while a fresh probe stays clean. `--check` is the trust gate for exactly this parallel-session case,
# so it must enumerate the live worktrees too. Read-only: it only rev-parses other sessions' trees.
# $2 (optional) is THIS probe's own admin dir, excluded by filesystem IDENTITY. It must be an exact
# identity match, never a name pattern: an earlier version skipped any worktree whose PATH contained
# the substring `/probe-iso-`, so a genuinely unverifiable sibling living under a directory merely
# NAMED that way was silently skipped and the submodule reported isolated ✓ — the same fail-open class
# as #2460, one level down. A sibling's admin entry is never excluded.
#
# Returns 1 when a linked worktree is confirmed to resolve elsewhere, and 2 when one could not be read
# (#3725): an unreadable gitdir, worktree list or admin entry, a worktree that cannot be entered or
# that git cannot resolve. Unread is never "none to check" — an unreadable `gitdir` record once made
# the sweep compare the CURRENT directory with itself and pass.
check_existing_worktrees() {
  local path=$1 skip_admin=${2:-} broken=0 unverified=0 mdir wtadmin gitfile wt got want
  # Iterate the LINKED-worktree admin dirs under the submodule gitdir directly, rather than
  # `git worktree list`: the submodule's MAIN checkout legitimately resolves to itself, and so does a
  # colliding linked worktree whose stray `core.worktree` points at the shared checkout — so
  # show-toplevel alone cannot tell them apart. Only linked worktrees live under `$mdir/worktrees/*`;
  # the main checkout is never listed there, so it is excluded without a fragile self-comparison.
  mdir=$(module_dir "$path") || mdir=''
  if [ -z "$mdir" ]; then
    warn "$path — ISOLATION UNKNOWN: cannot read its git directory, so its linked worktrees were not checked. Do not edit it."
    return 2
  fi
  if [ ! -d "$mdir/worktrees" ]; then
    provably_not_dir "$mdir/worktrees" && return 0
    warn "$path — ISOLATION UNKNOWN: cannot tell whether '$mdir/worktrees' exists, so its linked worktrees were not checked. Do not edit it."
    return 2
  fi
  # A list that cannot be read or searched globs to nothing, which would read as "no linked worktrees".
  if [ ! -r "$mdir/worktrees" ] || [ ! -x "$mdir/worktrees" ]; then
    warn "$path — ISOLATION UNKNOWN: cannot list its linked worktrees in '$mdir/worktrees'. Do not edit it."
    return 2
  fi
  for wtadmin in "$mdir"/worktrees/*/; do
    # The unmatched pattern itself when there are no entries.
    [ -e "$wtadmin" ] || continue
    # Skip ONLY this probe's own admin dir, by identity — see the header note above.
    if [ -n "$skip_admin" ] && [ -d "$skip_admin" ] && [ "${wtadmin%/}" -ef "$skip_admin" ]; then
      continue
    fi
    if [ ! -f "$wtadmin/gitdir" ]; then
      # git itself prunes an entry with no `gitdir` record, so it cannot host a live session — but an
      # entry this user cannot search hides that record rather than lacking it.
      [ -x "${wtadmin%/}" ] && continue
      warn "$path — ISOLATION UNKNOWN: cannot read linked worktree entry '${wtadmin%/}'. A parallel session may be using it — do not edit it."
      unverified=1
      continue
    fi
    # The `gitdir` admin file points at the worktree's own `.git` file; its parent is the worktree.
    gitfile=$(cat "$wtadmin/gitdir" 2>/dev/null) || gitfile=''
    if [ -z "$gitfile" ]; then
      warn "$path — ISOLATION UNKNOWN: cannot read where linked worktree entry '${wtadmin%/}' lives. A parallel session may be using it — do not edit it."
      unverified=1
      continue
    fi
    # With `worktree.useRelativePaths` it is relative to the admin directory.
    case "$gitfile" in /*) ;; *) gitfile=${wtadmin%/}/$gitfile ;; esac
    # Not `dirname`: a command substitution drops a newline that ends the folder's name.
    wt=${gitfile%/*}
    # A pruned/missing worktree dir cannot host a live colliding session — skip it, but only when it is
    # provably gone: under an ancestor this user cannot search, `-d` is false for a live one too.
    if [ ! -d "$wt" ]; then
      provably_not_dir "$wt" && continue
      warn "$path — ISOLATION UNKNOWN: cannot tell whether linked worktree '$wt' still exists. A parallel session may be using it — do not edit it."
      unverified=1
      continue
    fi
    # An UNSEARCHABLE worktree dir passes `-d` but cannot be entered, so neither read may abort or leak
    # to stderr: each resolves to empty, and an empty side means nothing was compared.
    # The `x` keeps a newline that ends the folder's name: without it, two different folders compare equal.
    want=$(cd "$wt" 2>/dev/null && pwd -P && printf x) || want=''
    want=${want%$'\nx'}
    got=$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null && printf x) || got=''
    got=${got%$'\nx'}
    [ -z "$got" ] || got=$(cd "$got" 2>/dev/null && pwd -P && printf x) || got=''
    got=${got%$'\nx'}
    if [ -z "$want" ] || [ -z "$got" ]; then
      warn "$path — ISOLATION UNKNOWN: existing linked worktree '$wt' cannot be read (git resolves it to '${got:-<unresolvable>}'), so it was not verified. A parallel session may be using it — do not edit it."
      unverified=1
    elif ! same_dir "$got" "$want"; then
      warn "$path — ISOLATION BROKEN: existing linked worktree '$wt' resolves to '$got', not its own path. A parallel session there is colliding — do not edit it."
      broken=1
    fi
  done
  [ "$broken" -eq 0 ] || return 1
  [ "$unverified" -eq 0 ] || return 2
}

# Can every linked worktree of module directory $1 be found? `pin_linked_worktrees` skips what it cannot
# read, and an unpinned worktree follows the shared `core.worktree`.
linked_worktrees_readable() {
  local list="$1/worktrees" wt
  if [ ! -d "$list" ]; then
    provably_not_dir "$list"
    return
  fi
  [ -r "$list" ] && [ -x "$list" ] || return 1
  for wt in "$list"/*/; do
    [ -d "$wt" ] || continue
    [ -x "${wt%/}" ] || return 1
    # An empty record names no folder, so there is no path to pin.
    [ ! -e "$wt/gitdir" ] || [ -n "$(cat "$wt/gitdir" 2>/dev/null)" ] || return 1
  done
}

# Pin every linked worktree of the module directory $1 to the path it actually lives at.
pin_linked_worktrees() {
  local mdir=$1 wt gitdir
  for wt in "$mdir"/worktrees/*/; do
    [ -d "$wt" ] || continue
    [ -f "$wt/gitdir" ] || continue
    { gitdir=$(cat "$wt/gitdir") && [ -n "$gitdir" ]; } || return 1
    # Not `dirname`: a command substitution drops a newline that ends the folder's name.
    # A relative record stays relative: git reads both from the admin directory.
    keep_lock git config -f "$wt/config.worktree" core.worktree "${gitdir%/*}" || return 1
  done
}

# Does the `ls-files -v` listing on standard input show a file that skip-worktree or assume-unchanged hides? In some
# locales `[a-z]` also matches the `H` of an ordinary file.
lists_hidden_files() { LC_ALL=C grep -q '^[a-zS]'; }

# Run git in checkout $1 whatever its `core.worktree` says: a stray or dangling one stops git, or redirects it.
git_here() {
  (unset GIT_INDEX_FILE GIT_DIR GIT_COMMON_DIR && keep_git_env=1 GIT_WORK_TREE=. git --no-replace-objects -C "$@" 2>/dev/null)
}

# Does the `.git` file of folder $1 name a git directory that is provably gone, like that of a removed linked worktree?
dead_git_link() {
  local link
  [ -f "$1/.git" ] && link=$(cat "$1/.git" 2>/dev/null) || return 1
  case "$link" in 'gitdir: '?*) link=${link#gitdir: } ;; *) return 1 ;; esac
  case "$link" in /*) ;; *) link="$1/$link" ;; esac
  provably_not_dir "$link"
}

# Refuse checkout $1 of module directory $2 when git's index and HEAD belong to another folder. After a move and a
# switch back to a commit from before it, the old folder still has its files; recording it would pair those with the
# commit the new folder is at. A stray path that names another session's worktree is no such folder: that is what
# `repair` moves. Changes nothing.
require_own_files() {
  local path=$1 mdir=$2 recorded own_gitdir other_gitdir shared changes pin file=''
  local remedy="move '$path' out of the way and keep it, because it can hold uncommitted changes or linked worktrees, then re-run to populate '$path' at its pinned commit; nothing was changed"
  read_recorded_tree "$mdir"
  recorded=$recorded_tree
  [ -n "$recorded" ] && ! same_dir "$recorded" "$path" || return 0
  if [ -e "$recorded/.git" ] && ! dead_git_link "$recorded"; then
    own_gitdir=$(git_here "$path" rev-parse --absolute-git-dir) ||
      unknown "could not read which git directory '$path' uses — nothing was changed; do not read or edit it"
    other_gitdir=$(git_here "$recorded" rev-parse --absolute-git-dir) ||
      unknown "could not read whether '$recorded' is another checkout of '$path' — nothing was changed; do not read or edit '$path'"
    ! same_dir "$own_gitdir" "$other_gitdir" ||
      die "git uses '$recorded' for this submodule, not '$path', so the files in '$path' can be an older version — $remedy"
    return 0
  fi
  [ -e "$recorded/.git" ] || provably_not_dir "$recorded/.git" ||
    unknown "could not tell whether '$recorded' is another checkout of '$path' — nothing was changed; do not read or edit '$path'"
  # That checkout is gone. Only this script records a path in `config.worktree`, so one found elsewhere is stray. When
  # `git mv` moved the folder it recorded that itself, and the files here are git's.
  git config -f "$mdir/config.worktree" core.worktree >/dev/null 2>&1 || return 0
  shared=$(git config -f "$mdir/config" core.worktree 2>/dev/null) || shared=''
  case "$shared" in '' | /*) ;; *) shared="$mdir/$shared" ;; esac
  ! same_dir "$shared" "$path" || return 0
  remedy="git last used '$recorded' for this submodule, which is gone, and the files in '$path' can be an older version, because %s — $remedy"
  changes=$(git_here "$path" status --porcelain --untracked-files=no) ||
    unknown "could not read the status of '$path' — nothing was changed; do not read or edit it"
  [ -z "$changes" ] || die "${remedy/\%s/they differ from the commit git is at}"
  # `status` cannot see a difference in a file marked skip-worktree or assume-unchanged.
  changes=$(git_here "$path" ls-files -v) ||
    unknown "could not read the index flags of '$path' — nothing was changed; do not read or edit it"
  ! lists_hidden_files <<<"$changes" || die "${remedy/\%s/skip-worktree or assume-unchanged can hide a difference}"
  # A file that the newer commit deleted is only untracked. It is told from build output by the pinned commit having it.
  pin=$(git rev-parse --verify --quiet ":0:$path") || pin=''
  while IFS= read -r -d '' file; do
    [ "$file" != / ] || break
    [ ! -e "$path/$file" ] && [ ! -L "$path/$file" ] ||
      die "${remedy/\%s/some are in its pinned commit but not in the commit git is at}"
  done < <(git_here "$path" diff-tree -r --no-renames --diff-filter=A --name-only -z HEAD "$pin" -- && printf '/\0')
  [ "$file" = / ] ||
    unknown "${remedy/\%s/the commit git is at could not be compared with the pinned one, which may not be fetched yet}"
}

# Move the stray shared core.worktree into each worktree's own per-worktree config. Idempotent.
repair() {
  local path=$1
  local mdir tree super_mdir

  # A failed read here is UNKNOWN, not a finding: a non-empty directory with no `.git` of its own still
  # resolves (to the superproject — caught below), so git returning nothing means it could not read the
  # submodule at all, e.g. a dangling `core.worktree`. Without the fallbacks, errexit ended the run with
  # git's own status (128) and no message.
  mdir=$(module_dir "$path") || mdir=''
  tree=$(module_tree "$path") || tree=''
  { [ -n "$mdir" ] && [ -d "$mdir" ] && [ -n "$tree" ]; } ||
    unknown "git cannot read a gitdir for '$path': its .git link does not resolve to a usable module directory (one removed, or left incomplete by an interrupted populate?) — inspect '$path/.git' and that module directory before changing either; refusing to repair it"

  # `git -C <dir>` walks UP when <dir> is not itself a repository, so a REGISTERED submodule path that
  # is non-empty but NOT initialised resolves to the SUPERPROJECT's gitdir — and repair would then pin
  # `core.worktree` in the PARENT repository's per-worktree config, redirecting the parent's own main
  # checkout at this directory. `is_populated` cannot catch it: it only asks whether the directory has
  # entries, and one leftover file is enough. A `.git` that exists but points outward reaches the same
  # place by a different route, so test the RESOLVED gitdir rather than the presence of a `.git` entry
  # (an existence check is subsumed by this one and provably never fires on its own). Fail closed: the
  # blast radius is the parent repo and every session sharing it (monorepo#2694).
  # No `|| true` and no silent fallback: `same_dir` fails closed on an empty path, which here would
  # SKIP the guard rather than trip it, so a failed probe must stop the run instead of quietly
  # disabling the check. A non-zero rev-parse is a failed read (UNKNOWN); so is a
  # zero-exit-no-output result.
  super_mdir=$(git rev-parse --path-format=absolute --git-common-dir) ||
    unknown "cannot resolve the superproject's gitdir — refusing to repair '$path' rather than skip the parent-escape check"
  [ -n "$super_mdir" ] ||
    unknown "cannot resolve the superproject's gitdir — refusing to repair '$path' rather than skip the parent-escape check"
  if same_dir "$mdir" "$super_mdir"; then
    # A submodule that moved up a level leaves its old checkout inside the new folder.
    local own parent
    own=$(expected_module_dir "$path")
    [ -z "$own" ] || read_recorded_tree "$own"
    if [ -n "$own" ] && [ -d "$recorded_tree" ]; then
      parent=$recorded_tree
      while [ -n "${parent%/*}" ] && [ "$parent" != "${parent%/*}" ]; do
        parent=${parent%/*}
        ! same_dir "$parent" "$path" ||
          die "'$path' still holds its old checkout '$recorded_tree' — move that folder out of '$path' and keep it, because it can hold uncommitted changes, then re-run 'submodule-init.sh $(printf '%q' "$path")'; nothing was changed"
      done
    fi
    die "'$path' resolves to the SUPERPROJECT's gitdir ('$mdir'), not its own — refusing to repair, because that would redirect the parent repository's checkout at '$path'. The directory has content but no usable '.git', so nothing here is a real submodule checkout: remove its stray contents, then re-run 'submodule-init.sh $(printf '%q' "$path")' to populate it at the pinned commit"
  fi

  # Verify WHICH repository this is before rewriting any of its configuration: a foreign checkout must
  # be refused untouched, not repaired and only then rejected by `probe` (monorepo#2941). This runs
  # after the parent-escape guard, which names the more specific failure when `.git` points outward.
  require_check "'$path' is not the repository .gitmodules registers — refusing to repair it" \
    "could not read which repository '$path' is — refusing to repair it" \
    origin_is_own "$path"

  linked_worktrees_readable "$mdir" ||
    unknown "could not read every linked worktree of '$path' in '$mdir/worktrees' — nothing was changed; do not read or edit it"
  require_own_files "$path" "$mdir"
  # Pin the tree this gitdir is actually checked out in — not a path we guessed.
  { keep_lock git config -f "$mdir/config" extensions.worktreeConfig true &&
    keep_lock git config -f "$mdir/config.worktree" core.worktree "$tree"; } ||
    unknown "could not record the path of '$path' (git's message is above) — do not read or edit it; fix that and re-run"
  keep_lock git config -f "$mdir/config" --unset-all core.worktree 2>/dev/null || true

  # Existing linked worktrees inherited the stray value — pin each to the path it actually lives at.
  pin_linked_worktrees "$mdir" ||
    unknown "could not record the path of every linked worktree of '$path' (git's message is above) — do not read or edit it; fix that and re-run"
}

# Fail closed: a submodule is isolated only if a throwaway worktree reports its OWN path as the
# toplevel. Returns (never exits) 0 isolated, 1 confirmed broken or the wrong repository, 2 could not
# be read (#3725), so callers can probe everything before deciding.
probe() {
  local path=$1 res=0

  is_populated "$path" || res=$?
  case "$res" in
  0) ;;
  1)
    warn "$path — not checked out here; nothing to probe"
    return 1
    ;;
  *)
    warn "$path — ISOLATION UNKNOWN: cannot list its directory, so it was not probed. Do not edit it."
    return 2
    ;;
  esac

  # THE collision, detected directly: the submodule is populated, but git resolves it to a DIFFERENT
  # checkout because a stray `core.worktree` points there. Report it — treating this as "not a
  # submodule" and skipping it (as an earlier version did) silently dropped the one case this whole
  # script exists to catch, and `--check` then exited 0 on a colliding tree.
  res=0
  resolves_to_itself "$path" || res=$?
  case "$res" in
  0) ;;
  1)
    warn "$path — ISOLATION BROKEN: git resolves it to '$(git -C "$path" rev-parse --show-toplevel 2>/dev/null)', not '$(module_tree "$path")'. Another checkout is sharing this working tree — do not edit it."
    return 1
    ;;
  *)
    warn "$path — ISOLATION UNKNOWN: git cannot resolve its top level (a dangling core.worktree, an unreadable gitdir or a failed git), so nothing was compared. Do not edit it."
    return 2
    ;;
  esac

  # A tree that resolves to itself can still be the WRONG repository: a registered path is only this
  # submodule if its origin is the repository `.gitmodules` names for it (monorepo#2941). Check it
  # BEFORE creating the probe worktree: `worktree add` checks files out and runs that repository's
  # `post-checkout` hook, so probing first would execute code from a repository about to be rejected.
  # Nested checkouts are not registered here; `probe_nested_checkouts` checks each against its own
  # parent's `.gitmodules` before probing it. A registration read that failed skips nothing: the origin
  # check would be skipped exactly as for an unregistered path, and the probe would pass unchecked.
  res=0
  is_registered_submodule "$path" || res=$?
  case "$res" in
  0) origin_is_own "$path" || return "$?" ;;
  1) ;;
  *)
    warn "$path — ISOLATION UNKNOWN: could not read whether .gitmodules registers it, so its origin was not checked. Do not edit it."
    return 2
    ;;
  esac

  # A unique probe dir per invocation: a fixed `.probe-iso` could collide with — and `rm -rf` — a
  # concurrent session's probe or a user's scratch dir. This script exists FOR overlapping sessions.
  local name="probe-iso-$$-${RANDOM}"
  local probe_dir="$path/$name"

  if ! keep_lock git -C "$path" worktree add --detach "$name" >/dev/null 2>&1; then
    warn "$path — ISOLATION UNKNOWN: could not create a probe worktree there, so isolation was not tested. Do not edit it."
    return 2
  fi

  # Capture the probe's REAL admin dir up front. `git worktree add` does NOT guarantee the admin dir
  # is named after the worktree: when `worktrees/<name>` already exists it counter-appends (adding
  # `probe-iso-1-2` against an existing entry yields `probe-iso-1-21`, measured on git 2.55.0). Then
  # `worktree remove` matches by PATH and drops the counter-appended one, so removing "$name" by name
  # afterwards would delete a DIFFERENT — possibly live — worktree's entry, destroying exactly the
  # sibling this scoping exists to protect. Resolve it, and remove that. `--work-tree` names the probe
  # explicitly so a stray shared `core.worktree` cannot stop git reading the probe's own `.git` link —
  # the sweep below would otherwise report the probe itself as an unreadable sibling.
  local probe_admin=''
  probe_admin=$(git -C "$probe_dir" --work-tree=. rev-parse --absolute-git-dir 2>/dev/null) ||
    probe_admin=''

  # Resolve both sides to physical paths (/tmp vs /private/tmp, symlinked checkouts) before comparing.
  local got want broken=0 unverified=0
  got=$(git -C "$probe_dir" rev-parse --show-toplevel 2>/dev/null) || got=''
  [ -z "$got" ] || got=$(cd "$got" 2>/dev/null && pwd -P) || got=''
  want=$(cd "$probe_dir" 2>/dev/null && pwd -P) || want=''

  if [ -z "$want" ]; then
    warn "$path — ISOLATION UNKNOWN: cannot enter the probe worktree just created there, so isolation was not tested. Do not edit it."
    unverified=1
  elif [ -z "$got" ]; then
    # git cannot resolve a worktree it just created. With a `core.worktree` in the shared config, that
    # value is the confirmed cause (every new worktree inherits it); without one, it is a failed read.
    if shared_core_worktree "$path"; then
      warn "$path — ISOLATION BROKEN: git cannot resolve a worktree created there, because the submodule's shared config sets a dangling core.worktree. Do not edit it."
      broken=1
    else
      warn "$path — ISOLATION UNKNOWN: git cannot resolve a worktree created there, so isolation was not tested. Do not edit it."
      unverified=1
    fi
  elif ! same_dir "$got" "$want"; then
    warn "$path — ISOLATION BROKEN: a worktree there resolves to '$got', not its own path ('$want'). Do not edit it — parallel sessions would collide."
    broken=1
  fi

  # A fresh probe passing does not clear existing live worktrees — enumerate and verify those too.
  # This MUST run BEFORE any cleanup below. `git worktree prune` deletes the admin entry of any
  # worktree whose tree is missing OR merely unverifiable, so pruning first destroyed the very
  # evidence this sweep reads: "no linked worktrees to verify" and "a linked worktree that cannot be
  # verified" became indistinguishable, and the second was reported as isolated ✓ (#2460). The sweep
  # skips this probe's own `probe-iso-*` entry, so running it first is safe.
  res=0
  check_existing_worktrees "$path" "$probe_admin" || res=$?
  case "$res" in
  0) ;;
  1) broken=1 ;;
  *) unverified=1 ;;
  esac

  # Clean up ONLY this probe's own entry. A repository-wide `git worktree prune` also deletes a
  # SIBLING session's admin entry whenever that session's tree is momentarily unreadable (restrictive
  # permissions, an unmounted volume, an in-flight chmod) — permanently breaking the parallel session
  # this script exists to protect. `worktree remove` already drops the admin entry on success; the
  # scoped rm is the fallback for when it does not, and it targets the RESOLVED admin dir rather than
  # a name that git may have counter-appended.
  keep_lock git -C "$path" worktree remove --force "$name" >/dev/null 2>&1 || true
  rm -rf "$probe_dir"
  if [ -n "$probe_admin" ]; then
    case "$probe_admin" in
    */worktrees/*) rm -rf "${probe_admin:?}" ;;
    esac
  fi

  # A confirmed break outranks an unread worktree.
  [ "$broken" -eq 0 ] || return 1
  [ "$unverified" -eq 0 ] || return 2
  printf 'submodule-init: %s — isolated ✓\n' "$path"
}

# Probe every initialized nested checkout beneath $1. Pin markers alone are insufficient: a nested
# repository can retain the expected HEAD while a stale shared core.worktree redirects commands into
# another session. `submodule foreach` visits initialized checkouts only; uninitialized/mismatched
# entries are rejected separately by the recursive status gate in `advance`. Returns like `probe`:
# 1 for a confirmed problem in any checkout, else 2 when one could not be read.
probe_nested_checkouts() {
  local path=$1 nested_rows row parent sm nested idx_flags res broken=0 unverified=0
  # One row per initialized nested checkout: its parent's top level and its path inside that parent,
  # so each can be checked against the `.gitmodules` of the repository that actually declares it.
  # shellcheck disable=SC2016 # $toplevel and $sm_path are expanded by `submodule foreach`.
  nested_rows=$(git --no-replace-objects -C "$path" submodule foreach --quiet --recursive \
    'printf "%s\t%s\n" "$toplevel" "$sm_path"') || {
    warn "$path — could not enumerate initialized nested submodules"
    return 2
  }
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    parent=${row%%$'\t'*}
    sm=${row#*$'\t'}
    nested=$(cd "$parent/$sm" 2>/dev/null && pwd -P) || {
      warn "$parent/$sm — could not resolve the nested submodule checkout"
      unverified=1
      continue
    }
    # WHICH repository first, before any command that could run its hooks (see `probe`).
    res=0
    origin_is_own -C "$parent" "$sm" || res=$?
    case "$res" in
    0) ;;
    1)
      broken=1
      continue
      ;;
    *)
      unverified=1
      continue
      ;;
    esac
    idx_flags=$(git --no-replace-objects -C "$nested" ls-files -v 2>/dev/null) || {
      warn "$nested — could not read nested submodule index flags"
      unverified=1
      continue
    }
    if lists_hidden_files <<<"$idx_flags"; then
      warn "$nested — nested submodule has assume-unchanged/skip-worktree files"
      broken=1
      continue
    fi
    res=0
    probe "$nested" || res=$?
    case "$res" in
    0) ;;
    1) broken=1 ;;
    *) unverified=1 ;;
    esac
  done <<<"$nested_rows"
  [ "$broken" -eq 0 ] || return 1
  [ "$unverified" -eq 0 ] || return 2
}

# Every `submodule.<name>.path` record in .gitmodules, as git prints it (`<key>\n<path>`, NUL-separated,
# so a path containing spaces or newlines arrives whole), then ONE trailer record, `exit <status>`, with
# git's exit status. Every key begins `submodule.`, so the trailer cannot be mistaken for a record. Read
# only through `load_registered_paths` or `origin_is_own`, which refuse a stream that lacks the trailer.
# An optional directory reads that repository's `.gitmodules` instead of this one.
all_paths() {
  local rc=0
  if [ -n "${1:-}" ] && [ "$1" != . ]; then
    git -C "$1" config -z -f .gitmodules --get-regexp '^submodule\..*\.path$' || rc=$?
  else
    git config -z -f .gitmodules --get-regexp '^submodule\..*\.path$' || rc=$?
  fi
  printf 'exit %s\0' "$rc"
}

# Read every path .gitmodules registers into the array `registered_paths`. Returns 0 when the read is
# proven whole, or 2 after reporting what the read returned (nothing was concluded).
#
# The startup check proves `.gitmodules` once, but every mode reads it again, and in CI one such read
# came back without a registered path and without an error (#5392). Through a process substitution,
# git's exit status is discarded, so a read that failed or was cut short looked like a list missing the
# path, or like no submodules at all: a correct path refused as unregistered (exit 1), or `--check` and
# `--all` succeeding (exit 0) having examined nothing. So the stream ends with git's status, and the list
# is accepted only when that trailer arrived and the outcome meets the same positive control as
# `gitmodules_enumerable`: `git config` exits 0 only after printing a match, so 0 with no paths is a lost
# read, and its exit 1 ("no match", but also a file it could not read) is believed only where the index
# records no gitlink.
load_registered_paths() {
  local rec rc='' n stray=0 control='' why
  registered_paths=()
  while IFS= read -r -d '' rec; do
    case "$rec" in
    submodule.*) registered_paths+=("${rec#*$'\n'}") ;;
    'exit '*) rc=${rec#exit } ;;
    *) stray=$((stray + 1)) ;;
    esac
  done < <(all_paths)
  n=${#registered_paths[@]}
  if [ -z "$rc" ]; then
    why="the read ended before git's exit status arrived, with $n path(s) read"
  elif [ -n "${rc//[0-9]/}" ]; then
    why="the read ended with a malformed exit status after $n path(s)"
  elif [ "$stray" -gt 0 ]; then
    why="git config exited $rc with $n path(s) and $stray unrecognised record(s) read"
  else
    [ "$rc" -eq 0 ] && [ "$n" -gt 0 ] && return 0
    if [ "$rc" -eq 1 ] && [ "$n" -eq 0 ]; then
      control=0
      index_records_gitlink || control=$?
      [ "$control" -ne 1 ] || return 0
    fi
    why="git config exited $rc with $n path(s) read"
    case "$control" in
    0) why="$why, yet the index records a submodule" ;;
    2) why="$why, and the index could not be read" ;;
    esac
  fi
  warn "cannot enumerate the submodules '$(pwd -P)/.gitmodules' registers ($why) — nothing was concluded"
  return 2
}

# "Initialised" means git actually treats it as its own repository here — again, asked, not assumed.
# Select into the array `initialised` every submodule that is CHECKED OUT here. Deliberately NOT "every
# submodule git resolves correctly": a colliding submodule resolves elsewhere, and filtering on that
# would drop it from the sweep — the fail-open this script must never have. Returns 2, like
# `load_registered_paths`, when the registered paths could not be enumerated.
#
# A directory that cannot be listed is selected too, so `probe` reports it UNKNOWN: skipping it as
# uninitialised let `--check` pass without examining it (#3725).
load_initialised_paths() {
  local p res
  initialised=()
  load_registered_paths || return 2
  for p in ${registered_paths[@]+"${registered_paths[@]}"}; do
    res=0
    is_populated "$p" || res=$?
    [ "$res" -eq 1 ] || initialised+=("$p")
  done
}

# Is $1 one of the paths declared in .gitmodules? Only these may have their config rewritten. Returns
# 0 registered, 1 not registered, 2 the registered paths could not be enumerated (reported by
# `load_registered_paths`). "Not registered" refuses the path as a finding, so it comes only from a read
# proven whole (#5392).
is_registered_submodule() {
  local p=$1 x
  load_registered_paths || return 2
  for x in ${registered_paths[@]+"${registered_paths[@]}"}; do
    [ "$x" = "$p" ] && return 0
  done
  return 1
}

# Refuse path $1 for mode $2 unless `.gitmodules` registers it: a finding (exit 1) when a whole read
# shows it is not registered, UNKNOWN (exit 2) when the read itself failed (#5392).
require_registered() {
  local path=$1 mode=$2 res=0
  is_registered_submodule "$path" || res=$?
  case "$res" in
  0) ;;
  1) refuse_unregistered "$path" "$mode" ;;
  *) unknown "cannot tell whether '$path' is a registered submodule, because the .gitmodules read above failed — refusing to $mode it; re-run" ;;
  esac
}

# Does the index record a gitlink? 0 yes, 1 no, 2 the index could not be read. The positive control
# that tells a `.gitmodules` registering nothing from a read that came back empty (#3724, #5392).
index_records_gitlink() {
  local stage
  stage=$(git ls-files --stage 2>/dev/null) || return 2
  grep -q '^160000 ' <<<"$stage"
}

# Refuse path $1 for mode $2 when `is_registered_submodule` rejected it, naming WHERE it looked
# (monorepo#3011). The script re-roots to the top level of the repository holding the CURRENT
# directory, so run from inside a submodule it reads THAT repository's `.gitmodules`, and a path the
# superproject does register reads as unregistered. Without the resolved root the refusal sends the
# reader hunting for a typo in a correct path. Run from inside a submodule, nothing was shown to be
# wrong — the helper was run from the wrong place — so that is a usage error (UNKNOWN, exit 2); at a
# top-level repository the path really is not registered, a finding (exit 1).
refuse_unregistered() {
  local path=$1 mode=$2 root parent
  root=$(pwd -P)
  parent=$(git rev-parse --show-superproject-working-tree 2>/dev/null) ||
    unknown "cannot tell whether '$root' is itself a submodule — refusing to $mode '$path'"
  if [ -n "$parent" ]; then
    unknown "'$path' is not a registered submodule in '$root/.gitmodules' — that repository is itself a submodule of '$parent'; run from there if the path is one of its submodules. Refusing to $mode"
  fi
  die "'$path' is not a registered submodule in '$root/.gitmodules' — refusing to $mode"
}

# A `.gitmodules` git cannot read once enumerated ZERO submodules through an unchecked process
# substitution, and `--check` reported success without examining any (Codex on #3724). Prove the
# enumeration once, before any mode relies on it, so an unreadable file is refused up front (each later
# read is checked again by `load_registered_paths`, #5392):
#   - an existing `.gitmodules` must be a readable regular file, and any `git config` status other
#     than 0 (matches) or 1 (no match) is a failed read;
#   - `git config` exits 1 for "no match" AND for a file it could not read (measured), so an EMPTY
#     enumeration is accepted only against a positive control: the index records no gitlink. A
#     missing, emptied, unreadable or redirected `.gitmodules` beside recorded submodules is UNKNOWN,
#     whatever the spelling of the failure. Review kept finding new ways for the read to come back
#     empty; checking the outcome against the index closes the class instead of each spelling.
gitmodules_enumerable() {
  local rc=0 control=0
  if [ -e .gitmodules ] || [ -L .gitmodules ]; then
    [ -f .gitmodules ] && [ -r .gitmodules ] || return 1
  fi
  git config -z -f .gitmodules --get-regexp '^submodule\..*\.path$' >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && return 0
  [ "$rc" -eq 1 ] || return 1
  index_records_gitlink || control=$?
  [ "$control" -eq 1 ]
}

# Reduce a remote URL to a comparable form. Only for github.com, where the SSH and HTTPS namespaces
# are known to name the same repository, do `https://`, `ssh://` and the scp-like `user@host:path`
# form collapse to `github.com/owner/repo` (with the `.git` suffix dropped and the case-blind owner
# and repository folded). Every other host keeps its transport, and every other scheme
# (`http://`, `git://`, `file://`, anything new) stays distinct: an allow-list, not a deny-list. A
# local path is compared as a path, `.git` suffix included, resolved physically when it exists so
# symlinked spellings of one directory compare equal.
normalize_url() {
  local u=${1%/} scheme='' host path
  case "$u" in
  /*)
    [ -d "$u" ] && u=$(cd "$u" && pwd -P)
    printf '%s' "$u"
    return
    ;;
  esac
  u=${u%.git}
  case "$u" in
  *://*)
    scheme=$(printf '%s' "${u%%://*}" | tr '[:upper:]' '[:lower:]')
    u=${u#*://}
    u=${u#*@}
    ;;
  *@*:*)
    scheme=ssh
    u=${u#*@}
    u="${u%%:*}/${u#*:}"
    ;;
  esac
  host=$(printf '%s' "${u%%/*}" | tr '[:upper:]' '[:lower:]')
  path=${u#*/}
  if [ "$host" = github.com ] && { [ "$scheme" = https ] || [ "$scheme" = ssh ]; }; then
    printf 'github.com/%s' "$(printf '%s' "$path" | tr '[:upper:]' '[:lower:]')"
    return
  fi
  printf '%s://%s/%s' "${scheme:-none}" "$host" "$path"
}

# A URL fit for a diagnostic: userinfo (`https://user:token@host/…`) and any query or fragment
# (`?access_token=…`) are dropped, so a credential embedded in a remote never reaches a terminal,
# CI log or run report.
redact_url() {
  printf '%s' "$1" | sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@#\1#; s#[?#].*$##'
}

# The single fetch URL of remote $2 (default `origin`) of the repository at $1. Git fetches from the
# FIRST of several values while `config --get` returns the LAST, so a second value could hide the URL
# git really uses; several values are ambiguous and print nothing (a mismatch for the caller). So does
# a missing remote. Returns 2, printing nothing, when git could not read the remote at all (#3725).
single_origin_url() {
  local urls remote=${2:-origin} rc=0
  # `remote get-url` applies `url.<base>.insteadOf` rewrites, so this is the URL git would really
  # fetch from — a rewrite cannot make a foreign repository read as the registered one.
  urls=$(git -C "$1" remote get-url --all "$remote" 2>/dev/null) || rc=$?
  # git exits 2 for "No such remote" — an answer about this repository, not a failed read.
  case "$rc" in
  0) ;;
  2) return 0 ;;
  *) return 2 ;;
  esac
  if [ "$(printf '%s\n' "$urls" | grep -c .)" -eq 1 ]; then printf '%s' "$urls"; fi
}

# Resolve a relative `.gitmodules` URL (arg 2) the way git does: against the default remote of the
# superproject at $1 (its branch's tracking remote, else `origin`), or its top-level directory when
# that remote has no URL. The recorded
# `submodule.<name>.url` is deliberately NOT used — it is per-checkout config that can be rewritten
# to name any repository, and a check that reads its expectation from there compares the submodule
# with whatever it was told to expect. Prints nothing (a mismatch for the caller) when the URL climbs
# above the base or the base is ambiguous, and returns 2 when the remote's URL could not be read.
resolve_relative_url() {
  local super=$1 rel=$2 base remote=origin branch
  # Git's default remote: the checked-out branch's tracking remote, else `origin`. A branch that
  # tracks itself (`.`) has no remote URL to resolve against, so it resolves to nothing.
  if branch=$(git -C "$super" symbolic-ref --quiet --short HEAD 2>/dev/null); then
    remote=$(git -C "$super" config --get "branch.$branch.remote" 2>/dev/null) || remote=origin
  fi
  [ "$remote" != . ] || return 0
  if git -C "$super" config --get "remote.$remote.url" >/dev/null 2>&1; then
    base=$(single_origin_url "$super" "$remote") || return 2
  else
    base=$(git -C "$super" rev-parse --show-toplevel 2>/dev/null) || base=''
  fi
  [ -n "$base" ] || return 0
  base=${base%/}
  while :; do
    case "$rel" in
    ./*) rel=${rel#./} ;;
    ../*)
      rel=${rel#../}
      case "$base" in
      */*) base=${base%/*} ;;
      *) return 0 ;;
      esac
      ;;
    *) break ;;
    esac
  done
  [ -n "$base" ] && printf '%s/%s' "$base" "$rel"
}

# Does the submodule at path $1 — relative to the superproject at `-C <dir>` (default: here) — have,
# as its origin, the repository that superproject's `.gitmodules` registers for that path? A second
# argument names the git directory to read the origin from, for a path that is not populated yet.
# Directory content and a self-resolving toplevel say where a checkout IS, not WHICH repository it
# is: a stray or misplaced clone passes both (monorepo#2941). The expectation comes only from the
# superproject's `.gitmodules` (a relative URL resolved as git resolves it), never from the
# per-checkout `submodule.<name>.url`, which git itself rewrites on `submodule sync`. Fails closed:
# an unreadable, missing or ambiguous origin or expectation is a mismatch, never a pass.
#
# Trust boundary: this detects a MISPLACED or MIS-WIRED checkout, the way the collisions this script
# exists for actually happen. It is not a defence against a hostile local repository. Whoever can
# write this machine's git config, hooks or working tree can already run code through any git
# command, so a check that assumed otherwise would protect nothing and could never be finished.
origin_is_own() {
  local super=. path key name want got shown
  if [ "$1" = -C ]; then
    super=$2
    shift 2
  fi
  path=$1
  shown=$path
  [ "$super" = . ] || shown="$super/$path"
  local rec rec_key rec_val keys=() rc='' n=0 stray=0
  while IFS= read -r -d '' rec; do
    case "$rec" in
    submodule.*)
      n=$((n + 1))
      rec_key=${rec%%$'\n'*}
      rec_val=${rec#*$'\n'}
      [ "$rec_val" = "$path" ] && keys+=("$rec_key")
      ;;
    'exit '*) rc=${rec#exit } ;;
    *) stray=$((stray + 1)) ;;
    esac
  done < <(all_paths "$super")
  # Every caller names a path it found in `.gitmodules`, so a read that ended early, failed, or now
  # lists nothing at all was lost; it is not an answer. Taken as one, it read as "no URL registered", a
  # finding (exit 1) instead of UNKNOWN (#5392).
  local why=''
  if [ -z "$rc" ]; then
    why="the read ended before git's exit status arrived, with $n path(s) read"
  elif [ -n "${rc//[0-9]/}" ] || [ "$stray" -gt 0 ] || [ "$rc" -ne 0 ] || [ "$n" -eq 0 ]; then
    why="git config exited $rc with $n path(s) and $stray unrecognised record(s) read"
  fi
  if [ -n "$why" ]; then
    warn "$shown — UNKNOWN: could not read which repository .gitmodules registers for it ($why), so nothing was concluded. Do not read or edit it."
    return 2
  fi
  # Two sections declaring one path register two repositories for it; neither is proven.
  if [ "${#keys[@]}" -gt 1 ]; then
    warn "$shown — .gitmodules registers this path more than once, so which repository it should be is ambiguous. Do not read or edit it."
    return 1
  fi
  key="${keys[0]:-}"
  name=${key#submodule.}
  name=${name%.path}
  # Tell an ANSWER (no URL registered, no or several origins: this checkout cannot be identified, a
  # finding) from a FAILED READ (git could not read the URL or the origin: UNKNOWN, #3725).
  local want_rc=0 got_rc=0
  want=''
  if [ -n "$key" ]; then
    want=$(git -C "$super" config -f .gitmodules --get "submodule.$name.url" 2>/dev/null) || want_rc=$?
    # `git config --get` exits 1 for a key that is not there; anything else is a failed read.
    if [ "$want_rc" -eq 1 ]; then
      want=''
      want_rc=0
    fi
  fi
  if [ "$want_rc" -eq 0 ]; then
    case "$want" in
    ./* | ../*)
      want=$(resolve_relative_url "$super" "$want") || want_rc=$?
      [ "$want_rc" -eq 2 ] || want_rc=0
      ;;
    '') ;;
    *) want=$(git -C "$super" ls-remote --get-url "$want" 2>/dev/null || printf '%s' "$want") ;;
    esac
  fi
  if [ -n "${2:-}" ]; then
    # Its `core.worktree` can name a folder that does not exist yet, which git refuses to work from.
    got=$(unset GIT_COMMON_DIR && keep_git_env=1 GIT_DIR=$2 GIT_WORK_TREE=$2 single_origin_url "$2") || got_rc=$?
  else
    got=$(single_origin_url "$super/$path") || got_rc=$?
  fi
  if [ "$want_rc" -ne 0 ] || [ "$got_rc" -ne 0 ]; then
    warn "$shown — UNKNOWN: a git read failed while checking which repository it is (its origin, or the URL .gitmodules registers), so nothing was concluded. Do not read or edit it."
    return 2
  fi
  if [ -z "$key" ] || [ -z "$want" ] || [ -z "$got" ]; then
    warn "$shown — cannot verify which repository it is: origin '$(redact_url "${got:-<none or several>}")', expected '$(redact_url "${want:-<unknown>}")'. Do not read or edit it."
    return 1
  fi
  if [ "$(normalize_url "$got")" != "$(normalize_url "$want")" ]; then
    local renamed=''
    # `submodule sync` does nothing for a path that is not populated, which is when $2 is given.
    [ -n "${2:-}" ] || renamed=" If the repository was only renamed, 'git submodule sync -- $(printf '%q' "$path")' updates the origin."
    warn "$shown — WRONG REPOSITORY: its origin is '$(redact_url "$got")', but .gitmodules registers '$(redact_url "$want")' for this path. Do not read or edit it.$renamed"
    return 1
  fi
}

# The name `.gitmodules` registers for path $1, which is what git names its module directory after (a
# name can differ from its path). Fails when no entry or several entries register that path.
registered_name() {
  local path=$1 rec rec_key rec_val name='' count=0
  while IFS= read -r -d '' rec; do
    rec_key=${rec%%$'\n'*}
    rec_val=${rec#*$'\n'}
    if [ "$rec_val" = "$path" ]; then
      name=${rec_key#submodule.}
      name=${name%.path}
      count=$((count + 1))
    fi
  done < <(git config -z -f .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null)
  [ "$count" -eq 1 ] && [ -n "$name" ] || return 1
  printf '%s' "$name"
}

# The main checkout's repository for the submodule at path $1, when a fresh checkout in THIS linked
# superproject worktree can borrow its objects; prints nothing otherwise (monorepo#3431).
#
# Every linked worktree clones each submodule it populates into its own admin directory, so one
# large submodule is stored once per worktree: 42 private KSail copies held 34.5 GB on 2026-09-20.
# `git submodule update --reference <store>` makes the new clone borrow the objects the main
# checkout already has and fetch only what is missing (measured 740 MB down to 6.7 MB).
#
# A borrower breaks if the store ever deletes an object it relies on, so the caller sets the store
# never to prune BEFORE borrowing, and borrows only when that setting took. Every "no" here is a
# plain full clone, which is always safe: a main checkout (it IS the store), a submodule this
# worktree has already cloned (git ignores --reference then), an ambiguous or unregistered path, a
# store that is absent or unreadable, an inherited GIT_DIR, GIT_WORK_TREE or GIT_COMMON_DIR, or
# SUBMODULE_INIT_NO_SHARED_STORE=1.
shared_object_store() {
  local path=$1 gitdir common name store
  [ "${SUBMODULE_INIT_NO_SHARED_STORE:-}" != 1 ] || return 0
  # An inherited git location variable can point the lookups below at ANOTHER checkout, whose store
  # would then be borrowed from and reconfigured. Where git was told where to look, do not borrow.
  [ -z "${GIT_DIR:-}${GIT_WORK_TREE:-}${GIT_COMMON_DIR:-}" ] || return 0
  gitdir=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 0
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  [ -n "$gitdir" ] && [ -n "$common" ] && [ "$gitdir" != "$common" ] || return 0
  name=$(registered_name "$path") || return 0
  [ ! -e "$gitdir/modules/$name" ] || return 0
  store="$common/modules/$name"
  [ -d "$store/objects" ] || return 0
  git --git-dir="$store" rev-parse --git-dir >/dev/null 2>&1 || return 0
  printf '%s\n' "$store"
}

# The spelling a submodule path argument is matched by. Registration is a literal string comparison, so
# `./applications/ksail`, a trailing slash or an absolute path inside the superproject named a registered
# submodule and still read as "not a registered submodule" (exit 1), a false finding about a path that
# IS registered. Relative to the superproject root, with no leading `./` and no trailing `/`. An absolute
# path reached through a symlinked alias of the root does not start with the physical `$super_root`, so
# its parent is resolved physically first; the last component is kept as typed.
normalize_path() {
  local p=$1 parent
  case "$p" in
  /*)
    p=${p%/}
    parent=$(cd -- "${p%/*}/" 2>/dev/null && pwd -P) && p="${parent%/}/${p##*/}"
    ;;
  esac
  case "$p" in
  "$super_root"/*) p=${p#"$super_root"/} ;;
  esac
  while [ "${p#./}" != "$p" ]; do p=${p#./}; done
  printf '%s' "${p%/}"
}

# This checkout's module directory, when THIS worktree owns it. A LINKED superproject worktree keeps its
# submodules' repositories under its own admin directory (.git/worktrees/<wt>/modules/<name>), which only
# this worktree writes. Prints nothing for the main checkout: its modules directory is the SHARED store
# that other sessions borrow from, so nothing there is ever cleared by this script.
own_module_dir() {
  local gitdir common
  gitdir=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 0
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  [ -n "$gitdir" ] && [ -n "$common" ] && [ "$gitdir" != "$common" ] || return 0
  expected_module_dir "$1"
}

# Refuse while git directory $2 of submodule $1 has staged changes, which populating it would discard. $3 says
# what the run has changed so far.
require_nothing_staged() {
  local path=$1 mdir=$2 state=$3 staged=0 quoted
  { [ -f "$mdir/HEAD" ] && [ -e "$mdir/index" ]; } || return 0
  module_git "$mdir" diff-index --cached --quiet HEAD -- 2>/dev/null || staged=$?
  [ "$staged" -le 1 ] || unknown "could not read the index of '$path' — $state"
  printf -v quoted '%q' "$mdir"
  [ "$staged" -eq 0 ] ||
    die "'$path' has uncommitted changes (staged) that populating it would discard — commit them with 'git -C $quoted --git-dir=. --work-tree=. commit' (on a branch, so they stay reachable), then re-run; $state"
}

# Where this script keeps its own files about the submodule being initialised: `<this>.unfinished` and
# `<this>.lock`. They are named after the submodule and lie beside `modules/`, so two names lead to the same files
# exactly where they lead to the same module directory, such as `Sub` and `sub` on a disk that ignores case.
# Name `a/b` has them in `a/sub/b/`, so no name is too long that git itself can use, and none is in another's way.
#
# `.unfinished` is written before a populate changes anything, and removed once the pinned files are verified.
# An unfinished populate and an ordinary checkout can look exactly alike on disk, so only this tells them apart:
# without it a populated checkout is the user's, whatever commit it is at and whatever files it lacks. It lists
# where HEAD stood before each populate and where git left it. When HEAD has moved since, someone has worked in the
# checkout, so it is theirs again. The detached commits in it are the ones populating leaves. Until it is
# removed, `refs/submodule-init/<commit>` in the submodule keeps git from pruning each of them.
state_file=''

# Set `state_file` for submodule $1.
name_state_file() {
  local path=$1 mdir gitdir key nested=/sub/
  state_file=''
  mdir=$(expected_module_dir "$path")
  [ -n "$mdir" ] ||
    unknown "could not tell which module directory '$path' uses (does .gitmodules register it more than once?) — nothing was changed"
  gitdir=$(git rev-parse --path-format=absolute --git-dir) ||
    unknown "could not name the lock of '$path' — nothing was changed"
  key=${mdir#"$gitdir"/modules/}
  state_file="$gitdir/submodule-init/${key//\//$nested}/state"
}

# Set `state_file` for submodule $1 and take its lock, so that no other run changes what this one decides on.
# The lock belongs to the open file, so it ends with this run however that stops.
lock_submodule() {
  local path=$1 rc=0 busy=75 wait=${SUBMODULE_INIT_LOCK_WAIT:-300}
  name_state_file "$path"
  { mkdir -p -- "${state_file%/*}" && : >>"$state_file.lock"; } 2>/dev/null ||
    unknown "could not write '$state_file.lock' — nothing was changed"
  exec 9>>"$state_file.lock"
  if command -v flock >/dev/null 2>&1; then
    # Without `-E` a busy lock exits 1, as a wrong option can.
    flock -E "$busy" -w "$wait" 9 || rc=$?
  elif command -v lockf >/dev/null 2>&1; then
    lockf -s -t "$wait" 9 || rc=$?
  else
    unknown "found neither 'flock' nor 'lockf' to lock '$path' with — nothing was changed"
  fi
  [ "$rc" -ne "$busy" ] ||
    unknown "could not lock '$path': another run of this script is still working on it — nothing was changed; wait for that run, then re-run"
  # The `lockf` of older macOS versions cannot lock an open file.
  [ "$rc" -eq 0 ] ||
    unknown "could not lock '$path': the lock tool failed with exit $rc (its message is above) — nothing was changed; it needs the 'flock' of util-linux or the 'lockf' of a newer macOS"
}

# The entries of HEAD's log in git directory $1, one per line and newest first; none before the first commit, or where
# git keeps no log. Further arguments go to git. It is read through git, which need not keep it in a file.
head_log() {
  module_git "$1" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1 || return 0
  module_git "$1" reflog --no-show-signature --date=unix --format='%H %gd %gs' "${@:2}" HEAD -- 2>/dev/null
}

# Where git directory $1 stands: `detached <commit> <log>` or `branch <ref> <commit> <log>`, or nothing when there
# is no repository yet. <log> stands for the newest two entries of HEAD's log, to which git adds one whenever something
# checks out or commits, also when that ends at the same place. One would not do: two checkouts of the same commit
# within a second give the same entry. Fails when the commit or the log cannot be read.
head_state() {
  local ref commit log
  [ -f "$1/HEAD" ] || return 0
  log=$(head_log "$1" -2) || return 1
  log=$(cksum <<<"$log") || return 1
  commit=$(module_git "$1" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || commit=''
  if ref=$(module_git "$1" symbolic-ref --quiet HEAD 2>/dev/null); then
    # Only a branch that does not exist yet has no commit.
    [ -n "$commit" ] || ! module_git "$1" rev-parse --verify --quiet "$ref" >/dev/null 2>&1 || return 1
    printf 'branch %s %s %s\n' "$ref" "${commit:-unborn}" "${log/ /-}"
  else
    [ -n "$commit" ] && printf 'detached %s %s\n' "$commit" "${log/ /-}"
  fi
}

# Record that submodule $1 is about to be populated, and where its git directory $2 stands, or `new` when git
# still has to clone it. What earlier unfinished runs recorded stays listed. Keep a detached commit, which
# populating can leave on no branch.
start_populate() {
  local state commit
  state=$(head_state "$2") ||
    unknown "could not read the commit '$1' is at — nothing was changed"
  state=${state:-new}
  { printf '%s\n' "$state" >>"$state_file.unfinished"; } 2>/dev/null ||
    unknown "could not write '$state_file.unfinished' for '$1' — nothing was changed"
  case "$state" in detached\ *) ;; *) return 0 ;; esac
  commit=${state#detached }
  commit=${commit%% *}
  keep_lock module_git "$2" update-ref "refs/submodule-init/$commit" "$commit" ||
    unknown "could not keep commit $commit of '$1' (git's message is above), so it was not populated — fix that and re-run"
}

# Record where git left git directory $2 of submodule $1. That need not be the pinned commit that was checked
# before: for a branch named exactly like that commit, git checks out the branch.
record_populated() {
  local state
  state=$(head_state "$2") ||
    unknown "could not read the commit '$1' is at — do not read or edit it"
  [ -z "$state" ] || { printf 'at %s\n' "$state" >>"$state_file.unfinished"; } 2>/dev/null ||
    unknown "could not write '$state_file.unfinished' for '$1' — do not read or edit it"
}

# Whether git directory $1 still stands where an unfinished run started or left it. Otherwise someone has used git
# in that checkout since, and it is theirs. Git moves HEAD last, so a run that was killed after that had
# completed the checkout. In a new clone HEAD's log has only the entry of the clone itself. Where git
# keeps no log, `new` counts until the run records where git left the clone.
left_by_run() {
  local state line entries
  state=$(head_state "$1") || unknown "could not read the commit or the log of HEAD in '$1' — nothing was changed"
  entries=$(head_log "$1") || unknown "could not read the log of HEAD in '$1' — nothing was changed"
  entries=$(grep -c . <<<"$entries") || entries=0
  # shellcheck disable=SC2094 # The loop and its grep only read this file.
  while IFS= read -r line; do
    case "$line" in
    "$state" | "at $state") return 0 ;;
    new)
      [ "$entries" -ne 1 ] || return 0
      [ "$entries" -ne 0 ] || grep -q '^at ' "$state_file.unfinished" || return 0
      ;;
    esac
  done <"$state_file.unfinished"
  return 1
}

# Refuse unless submodule $1 is at its pinned commit. Git takes a branch that is named exactly like that commit
# for it, and the pin is read again because it can have changed since the earlier checks.
require_at_pin() {
  local pin head
  # shellcheck disable=SC2015 # Either failed read must stop here.
  pin=$(git rev-parse --verify --quiet ":0:$1") &&
    head=$(git -C "$1" rev-parse --verify --quiet HEAD 2>/dev/null) ||
    unknown "could not compare '$1' with its pinned commit — do not read or edit it"
  [ "$pin" = "$head" ] ||
    die "'$1' was populated at commit $head, not at its pinned commit $pin (a newer pin, or a branch with that name?) — do not read or edit it; re-run to finish it"
}

# Check out pinned commit $2 in submodule $1, which an earlier run did not finish. Without `--force`, and with
# ignored files protected too, git overwrites nothing and names the files that are in the way.
finish_checkout() {
  local rc=0
  keep_lock git --no-replace-objects -C "$1" checkout --quiet --no-overwrite-ignore \
    --no-recurse-submodules --detach "$2^{commit}" || rc=$?
  record_populated "$1" "$(expected_module_dir "$1")"
  [ "$rc" -eq 0 ] ||
    die "'$1' was not completely populated by an earlier run, and git could not finish it at its pinned commit $2 (git's message is above) — nothing was overwritten: if it names files that are in the way, move them out of '$1', then re-run; do not read or edit it until then"
}

# Record that submodule $1 has all of its pinned files. Refuse while a commit that populating left is on no
# branch: git reads the pin itself, so it can differ from the one that was checked before.
finish_populate() {
  local commits commit mdir head
  commits=$(cat -- "$state_file.unfinished") ||
    unknown "could not read '$state_file.unfinished' for '$1' (the message is above) — do not read or edit it"
  mdir=$(expected_module_dir "$1")
  head=$(module_git "$mdir" rev-parse --verify --quiet HEAD 2>/dev/null) || head=''
  commits=$(sed -n 's/^detached \([0-9a-f]*\) .*/\1/p' <<<"$commits")
  while IFS= read -r commit; do
    [ -z "$commit" ] || require_named_commits "$1" "$mdir" "$head" "$commit"
  done <<<"$commits"
  rm -f -- "$state_file.unfinished" ||
    unknown "'$1' is populated, but '$state_file.unfinished' could not be removed (the message is above) — remove it, then re-run"
  while IFS= read -r commit; do
    [ -z "$commit" ] || keep_lock module_git "$mdir" update-ref -d "refs/submodule-init/$commit" ||
      warn "$1 — could not remove refs/submodule-init/$commit (git's message is above), which only keeps that commit from being pruned"
  done <<<"$commits"
}

# Whether the folder with only its `.git` link to git directory $1 was never checked out: there is no index, or
# a populate is unfinished and the index is still the old commit's. Restoring that commit's files would finish
# at the wrong commit.
never_checked_out() {
  [ -e "$1/index" ] || return 0
  [ -e "$state_file.unfinished" ] && left_by_run "$1" && module_git "$1" diff-index --cached --quiet HEAD -- 2>/dev/null
}

# The commit that git directory $1 is at, or nothing when it is on a branch or is no repository yet. Fails when
# that commit cannot be read.
detached_commit() {
  [ -f "$1/HEAD" ] || return 0
  module_git "$1" symbolic-ref --quiet HEAD >/dev/null 2>&1 ||
    module_git "$1" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null
}

# Refuse while the detached HEAD of git directory $2 has commits that nothing else names, not even pinned
# commit $3: checking out the pin for submodule $1 would leave them to be collected. With $4, check that
# commit instead of HEAD.
require_named_commits() {
  local path=$1 mdir=$2 pin=$3 head=${4:-} count quoted known=('--exclude=refs/submodule-init/*' '--glob=refs/*')
  [ -n "$head" ] || head=$(detached_commit "$mdir") ||
    unknown "could not read the commit '$path' is at — do not read or edit it"
  [ -n "$head" ] || return 0
  [ -z "$pin" ] || ! module_git "$mdir" cat-file -e "$pin^{commit}" 2>/dev/null || known+=("$pin^{commit}")
  count=$(module_git "$mdir" rev-list --count "$head" --not "${known[@]}" 2>/dev/null) ||
    unknown "could not tell whether '$path' has commits on no branch — do not read or edit it"
  printf -v quoted '%q' "$mdir"
  [ "$count" -eq 0 ] ||
    die "'$path' has $count commit(s) on no branch, which checking out its pinned commit would leave unreachable — keep them with 'git -C $quoted --git-dir=. --work-tree=. branch kept-${head:0:12} \"$head^{commit}\"', then re-run"
}

# Set `recorded_tree` to the main checkout path recorded for module directory $1, or to '' when there is none.
# NUL-delimited, because `$(...)` drops trailing newlines and could make two different paths compare equal.
recorded_tree=''
read_recorded_tree() {
  IFS= read -r -d '' recorded_tree < <(git config -z -f "$1/config.worktree" core.worktree 2>/dev/null) ||
    IFS= read -r -d '' recorded_tree < <(git config -z -f "$1/config" core.worktree 2>/dev/null) || recorded_tree=''
  case "$recorded_tree" in
  '' | /*) ;;
  *) recorded_tree="$1/$recorded_tree" ;;
  esac
}

# Run git on module directory $1 itself, whatever checkout its `core.worktree` names.
module_git() {
  local mdir=$1
  shift
  git --no-replace-objects -C "$mdir" --git-dir=. --work-tree=. "$@"
}

# Make sure module directory $1 holds commit $2, fetching it the way `git submodule update` would.
fetch_commit() {
  local mdir=$1 commit=$2 branch remote=origin
  module_git "$mdir" cat-file -e "$commit^{commit}" 2>/dev/null && return 0
  # The full ref: `--short` prints `heads/<name>` when a tag has the branch's name.
  if branch=$(module_git "$mdir" symbolic-ref --quiet HEAD 2>/dev/null); then
    remote=$(module_git "$mdir" config --get "branch.${branch#refs/heads/}.remote" 2>/dev/null) || remote=origin
  fi
  # Not every server hands out a commit by its ID, so ask for the branches first, as git does. That can fail
  # where the commit itself can be fetched, such as when a configured branch is gone.
  keep_lock module_git "$mdir" fetch --quiet --no-recurse-submodules "$remote" || true
  module_git "$mdir" cat-file -e "$commit^{commit}" 2>/dev/null ||
    keep_lock module_git "$mdir" fetch --quiet --no-recurse-submodules "$remote" "$commit"
}

# The main module directory this worktree uses for path $1. Prints nothing when it cannot be named.
expected_module_dir() {
  local gitdir name
  gitdir=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 0
  # Git names the module directory after the submodule NAME, which can differ from its path. A name it
  # would refuse (one with a `..` component, or absolute) names no directory here.
  name=$(registered_name "$1") || return 0
  # Git accepts `./sub` and `a//sub` too, and they are the same directory as `sub` and `a/sub`.
  name="/$name/"
  case "$name" in */../* | //*) return 0 ;; esac
  while :; do
    case "$name" in
    */./*) name="${name%%/./*}/${name#*/./}" ;;
    *//*) name="${name%%//*}/${name#*//}" ;;
    *) break ;;
    esac
  done
  name=${name#/}
  name=${name%/}
  [ -n "$name" ] || return 0
  printf '%s/modules/%s' "$gitdir" "$name"
}

# A submodule that MOVED keeps its name, so populating its new path reuses the module directory it already
# has. That directory's `config.worktree` still names the OLD path, and git reads it before the shared
# value `git submodule update` writes: git then checked every file out into the old folder, left the new
# one with only its `.git`, and exited 0 (monorepo#5575). So before git populates a reused module
# directory, record the new path there. Pin the linked worktrees first: an unpinned one resolves to
# whatever shared value git writes until `repair` runs, which would aim a live session at the new folder.
#
# The old checkout and the new one share an index, which git replaces, so staged work there would be lost.
# Read that index itself: it is the one at stake whatever the recorded path says. Changes in the old folder
# are refused too. Its files are never touched. Its `.git` link stays, so git commands there act on the new
# checkout: without the link they would walk up and act on the superproject instead.
#
# There is no undo. Everything likely to fail, fetching the pinned commit included, happens before the first
# write; a failure after it leaves the new path recorded, which a re-run completes once no file is in
# the way: files git already wrote count as such until they are moved. Sets `relocated`.
relocated=0
relocate_module() {
  local path=$1 mdir recorded recorded_gitdir='' changes pin moved=0 old_checkout=0 quoted
  relocated=0
  mdir=$(expected_module_dir "$path")
  [ -n "$mdir" ] ||
    unknown "could not tell which module directory '$path' uses (does .gitmodules register it more than once?) — nothing was changed"
  if [ ! -f "$mdir/HEAD" ]; then
    # A new clone has none of the commits that a run on an earlier one recorded.
    rm -f -- "$state_file.unfinished"
    start_populate "$path" "$mdir"
    return 0
  fi
  # Git populates nothing through a symbolic link, so the new path must not be recorded for one.
  local part=$path
  while :; do
    [ ! -L "$part" ] ||
      die "'$part' is a symbolic link, and git does not populate a submodule through one — nothing was changed; remove the link, then re-run"
    case "$part" in */*) part=${part%/*} ;; *) break ;; esac
  done
  linked_worktrees_readable "$mdir" ||
    unknown "could not read every linked worktree of '$path' in '$mdir/worktrees' — nothing was changed"

  read_recorded_tree "$mdir"
  recorded=$recorded_tree
  if [ -n "$recorded" ] && ! same_dir "$recorded" "$super_root/$path"; then
    moved=1
    if [ -d "$recorded" ]; then
      # `GIT_WORK_TREE` overrides a stray relative `core.worktree`, which stops git in a linked worktree.
      recorded_gitdir=$(unset GIT_DIR GIT_COMMON_DIR && keep_git_env=1 GIT_WORK_TREE=. git -C "$recorded" rev-parse --absolute-git-dir 2>/dev/null) || recorded_gitdir=''
      [ -n "$recorded_gitdir" ] ||
        unknown "could not read which repository the old checkout '$recorded' of '$path' is — nothing was changed"
    elif ! provably_not_dir "$recorded"; then
      # `-d` is also false when a parent folder cannot be searched, which says nothing about the checkout.
      unknown "could not tell whether the old checkout '$recorded' of '$path' still exists — nothing was changed"
    fi
  fi
  # Always, also on a re-run or when no old path is recorded: everything below writes to that directory.
  # `config -f`, not `remote set-url`: git refuses to work in a module directory whose folder is missing.
  printf -v quoted '%q' "$mdir/config"
  require_check "the module directory '$mdir' that '$path' would reuse is not the repository .gitmodules registers — nothing was changed; if the repository was only renamed, set its new URL with 'git config -f $quoted remote.origin.url <url>' and re-run" \
    "could not read which repository the module directory '$mdir' of '$path' is — nothing was changed" \
    origin_is_own "$path" "$mdir"
  pin=$(git rev-parse --verify --quiet ":0:$path") || pin=''
  # Fetch before looking for work to keep: a fetch can take long enough for more to be staged meanwhile.
  if [ "$moved" -eq 1 ]; then
    [ -n "$pin" ] || unknown "could not read the commit '$path' is pinned at — nothing was changed"
    fetch_commit "$mdir" "$pin" ||
      unknown "could not fetch commit $pin of '$path' (git's message is above) — nothing was changed"
  fi
  # Always, too: populating replaces this index even when an earlier run already recorded the new path. The
  # command works while neither folder can be used.
  require_nothing_staged "$path" "$mdir" "nothing was changed"
  if [ "$moved" -eq 1 ]; then
    # A folder of another repository, or a linked worktree of this one, is not the old checkout.
    if same_dir "$recorded_gitdir" "$mdir"; then
      old_checkout=1
      changes=$(git --no-replace-objects -C "$recorded" status --porcelain --untracked-files=no 2>/dev/null) ||
        unknown "could not read the status of the old checkout '$recorded' of '$path' — nothing was changed"
      [ -z "$changes" ] ||
        die "'$path' moved here from '$recorded', which has uncommitted changes — commit them there on a branch, then re-run; nothing was changed"
      # `status` cannot see an edit to a file marked skip-worktree or assume-unchanged.
      changes=$(git --no-replace-objects -C "$recorded" ls-files -v 2>/dev/null) ||
        unknown "could not read the index flags of the old checkout '$recorded' of '$path' — nothing was changed"
      ! lists_hidden_files <<<"$changes" ||
        die "'$path' moved here from '$recorded', where skip-worktree or assume-unchanged can hide changes — clear those flags there, then re-run; nothing was changed"
    fi
    relocated=1
  fi
  require_named_commits "$path" "$mdir" "$pin"
  [ "$old_checkout" -eq 0 ] ||
    warn "$path — moving from '$recorded'. That folder keeps its files, but git commands in it will act on '$path' from now on"

  start_populate "$path" "$mdir"
  { pin_linked_worktrees "$mdir" &&
    keep_lock git config -f "$mdir/config" extensions.worktreeConfig true &&
    keep_lock git config -f "$mdir/config.worktree" core.worktree "$super_root/$path"; } ||
    unknown "could not record the new path of '$path' (git's message is above), so it was not populated — do not read or edit it; fix that and re-run"
}

# Refuse submodule $1 if its index hides tracked files. `status` cannot see those, which is how a sparse
# checkout leaves pinned files out. A populate that finished has neither flag.
require_no_hidden_files() {
  local flags
  flags=$(git --no-replace-objects -C "$1" ls-files -v 2>/dev/null) ||
    unknown "could not read the index flags of freshly populated '$1' — do not read or edit it"
  ! lists_hidden_files <<<"$flags" ||
    die "'$1' is INCOMPLETE: tracked files are hidden by skip-worktree or assume-unchanged (a sparse checkout?) — do not read or edit it"
}

init_repair_probe() {
  local path=${1%/}
  # Only ever mutate config for a path git actually registers as a submodule. Handed a linked
  # worktree path (or any other populated directory) by mistake, `repair` would rewrite the shared
  # submodule gitdir's `core.worktree` to point THERE — recreating the exact cross-session collision
  # this script exists to prevent. Validate against .gitmodules first and fail closed.
  require_registered "$path" repair
  # Registration compares the raw `.gitmodules` string, so a registered path with a `..` component (or an
  # absolute one) passes it. Joined onto this worktree's module directory by `own_module_dir`, such a path
  # names a directory outside `modules`, which the interrupted-populate cleanup below would delete.
  case "/$path/" in
  */../* | //*) die "'$path' is registered with an absolute path or a '..' component — refusing to repair or populate it" ;;
  esac

  # Before anything is looked at: a decision made earlier could be about what another run has since replaced.
  lock_submodule "$path"

  # A directory that cannot be listed is neither "populated" nor "empty": refuse it rather than
  # repair or clone into what could not be seen.
  local populated=0
  is_populated "$path" || populated=$?
  [ "$populated" -ne 2 ] ||
    unknown "cannot list '$path' — refusing to repair or populate what cannot be seen"
  # A populate that stopped before git checked anything out leaves only the `.git` link. That is populated below, once every check has passed, not taken for a checkout with nothing missing.
  local link_dir stale_link=0 quoted
  printf -v quoted '%q' "$path"
  if [ "$populated" -eq 0 ] && [ -f "$path/.git" ] && [ "$(ls -A "$path")" = .git ]; then
    link_dir=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null) || link_dir=''
    if same_dir "$link_dir" "$(expected_module_dir "$path")" && never_checked_out "$link_dir"; then
      stale_link=1
      populated=1
    fi
  fi
  if [ "$populated" -eq 0 ]; then
    # Already checked out here: only its isolation can be stale, so repair the stray `core.worktree`
    # IN PLACE and stop. Do NOT run `git submodule update` — its checkout update strategy would
    # detach/move this tree back to the pinned gitlink commit, silently discarding a local branch or
    # ahead-of-pin work. Populating is the only thing update is for, and this tree is already
    # populated.
    repair "$path"
    # An interrupted populate can leave `.git` in place with only part of the pinned files on disk. The
    # tree is non-empty, so the checks below never run for it, and isolation alone would report a partial
    # checkout as populated (measured 2026-10-17: 137 tracked files missing, exit 0). Refuse it and name
    # the restore, which touches only the missing files.
    # Without an index git lists nothing as missing. Only an unfinished run is finished then: another checkout
    # stays at its commit.
    local missing_files index_file
    index_file=$(git -C "$path" rev-parse --path-format=absolute --git-path index 2>/dev/null) ||
      unknown "could not find the index of '$path' — do not read or edit it"
    local pin head changes unfinished=0 taken=0
    pin=$(git rev-parse --verify --quiet ":0:$path") || pin=''
    if [ -e "$state_file.unfinished" ] && same_dir "${index_file%/index}" "$(expected_module_dir "$path")"; then
      if left_by_run "${index_file%/index}"; then
        unfinished=1
      else
        # Git still moves HEAD, or was killed while it did.
        [ ! -e "${index_file%/index}/HEAD.lock" ] ||
          unknown "'${index_file%/index}/HEAD.lock' exists, so git is still working on '$path' or was stopped in it — do not read or edit it; if no git runs there, remove that file, check out the commit you need with git, and re-run"
        taken=1
        warn "$path — an earlier run did not finish it, but it has been completed or checked out since, so it stays at its commit; use --advance if it should be at its pinned commit"
      fi
    fi
    [ "$unfinished" -eq 1 ] || [ -e "$index_file" ] ||
      die "'$path' has files but no index, so what is missing cannot be told — rebuild the index with 'git --no-replace-objects -C $quoted reset', which changes no file and stays at the same commit, then re-run, and use --advance if it should be at its pinned commit; do not read or edit it until then"
    if [ "$unfinished" -eq 1 ]; then
      [ -n "$pin" ] ||
        unknown "could not read the commit '$path' is pinned at (an unresolved merge?), so it cannot be finished — do not read or edit it; fix that and re-run"
      # The pin can be newer than the one an earlier run fetched.
      fetch_commit "${index_file%/index}" "$pin" ||
        unknown "could not fetch commit $pin that '$path' is pinned at (git's message is above) — fix that and re-run; do not read or edit it until then"
    fi
    # An earlier run did not finish. Git writes files, then the index, then HEAD, so it is done only at the
    # pinned commit with every file in place.
    if [ "$unfinished" -eq 1 ]; then
      head=$(git -C "$path" rev-parse --verify --quiet HEAD 2>/dev/null) ||
        unknown "could not read the commit '$path' is at — do not read or edit it"
      if [ "$pin" != "$head" ] || [ ! -e "$index_file" ]; then
        require_named_commits "$path" "${index_file%/index}" "$pin"
        # Someone can have used git there while the pin was fetched.
        left_by_run "${index_file%/index}" ||
          unknown "'$path' was checked out by something else while this run was working on it, so it was left alone — re-run"
        finish_checkout "$path" "$pin"
      fi
    fi
    missing_files=$(git --no-replace-objects -C "$path" ls-files --deleted 2>/dev/null) ||
      unknown "could not list the tracked files of '$path' — do not read or edit it"
    if [ -n "$missing_files" ]; then
      die "'$path' is populated but $(printf '%s\n' "$missing_files" | grep -c .) tracked file(s) are missing from its checkout (an interrupted populate?) — list them with 'git -C $quoted ls-files --deleted' and restore each with 'git --no-replace-objects -C $quoted checkout --no-recurse-submodules -- <file>'; do not read or edit it until then"
    fi
    if [ "$unfinished" -eq 1 ]; then
      changes=$(git --no-replace-objects -C "$path" status --porcelain --untracked-files=no 2>/dev/null) ||
        unknown "could not read the status of '$path' — do not read or edit it"
      [ -z "$changes" ] ||
        die "'$path' was not completely populated by an earlier run: some files differ from its pinned commit — list them with 'git -C $quoted status', move any you need out of '$path', restore each with 'git --no-replace-objects -C $quoted checkout --no-recurse-submodules HEAD -- <file>', then re-run (a nested submodule is listed until it is at its own pinned commit); do not read or edit it until then"
      require_no_hidden_files "$path"
      require_at_pin "$path"
    fi
    # That can also have been git completing a run of which only the script was killed. Then these two show that it
    # did not check out what is pinned.
    if [ "$taken" -eq 1 ]; then
      require_no_hidden_files "$path"
      [[ ! "$(git -C "$path" symbolic-ref --quiet HEAD 2>/dev/null)" =~ ^refs/heads/[0-9a-f]{40,64}$ ]] || require_at_pin "$path"
    fi
    [ "$((unfinished + taken))" -eq 0 ] || finish_populate "$path"
  else
    # Fresh (empty) submodule: populate it at its pinned commit, then relocate the `core.worktree`
    # that `git submodule update` writes into the shared config.
    # `--checkout` overrides a configured `submodule.<name>.update` (which can name a shell command),
    # and no replace refs may substitute a different tree for the pinned commit. The path is a
    # literal pathspec: a registered name like `:(glob)*` would otherwise select other submodules.
    #
    # Borrow the main checkout's objects when that is safe (see `shared_object_store`). The store is
    # told never to prune first; if that cannot be written, clone in full instead of borrowing from a
    # store that may later delete what this checkout needs.
    # An interrupted populate can leave this worktree's own module directory without a HEAD: a SIGTERM
    # can leave it empty, a SIGKILL can leave it partly written. Git will not resume a directory that is
    # not a repository, so `submodule update` exits 128 on every retry, before this script says anything.
    # Clear it only when it is THIS worktree's (see own_module_dir) and the checkout is still empty, which
    # is this branch, so nothing git could have resumed is lost. The main checkout's directory is the
    # shared store and is never cleared.
    # A directory that cannot be searched looks like one without a HEAD, but may hold work.
    local own_mdir
    own_mdir=$(expected_module_dir "$path")
    [ -f "$own_mdir/HEAD" ] || provably_not_dir "$own_mdir/HEAD" ||
      unknown "could not look inside the module directory '$own_mdir' of '$path' — nothing was changed"
    own_mdir=$(own_module_dir "$path") || own_mdir=''
    if [ -n "$own_mdir" ] && [ -d "$own_mdir" ] && [ ! -f "$own_mdir/HEAD" ]; then
      # The repository of a submodule named `a/b` is inside the directory of one named `a`.
      [ -z "$(find "$own_mdir" -mindepth 2 -type d -name objects 2>&1)" ] ||
        unknown "the incomplete module directory '$own_mdir' of '$path' holds another repository — nothing was changed; inspect it"
      rm -rf -- "$own_mdir"
      warn "$path — cleared the incomplete module directory an interrupted populate left in this worktree"
    fi
    local store reference=()
    store=$(shared_object_store "$path") || store=''
    if [ -n "$store" ] && git --git-dir="$store" config gc.pruneExpire never 2>/dev/null &&
      [ "$(git --git-dir="$store" config --get gc.pruneExpire 2>/dev/null)" = never ]; then
      reference=(--reference "$store")
    fi
    relocate_module "$path"
    # Again, right before git replaces the index: this narrows the time in which other work can be staged. The
    # link goes after it, so a refusal leaves git commands in the folder acting on the submodule.
    require_nothing_staged "$path" "$(expected_module_dir "$path")" "'$path' was not populated"
    # With the link in place git would take the folder for a finished checkout and write no files.
    [ "$stale_link" -eq 0 ] || rm -f -- "$path/.git" ||
      unknown "could not remove the unfinished '$path/.git' (the message is above), so '$path' was not populated — do not read or edit it; fix that and re-run"
    # A git failure here is UNKNOWN with this script's own line, not git's raw status (128) ending the run
    # silently under errexit: nothing was checked out, so there is nothing to repair or conclude.
    # Git clears `GIT_NO_REPLACE_OBJECTS` on the way into the submodule but passes configuration on.
    # With `submodule.recurse` git would also write to nested submodules, which are still in the old folder.
    local update_rc=0
    GIT_NO_REPLACE_OBJECTS=1 \
      GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }'core.useReplaceRefs=false' 'submodule.recurse=false'" \
      keep_lock git submodule update --init --checkout \
      ${reference[@]+"${reference[@]}"} -- ":(literal)$path" || update_rc=$?
    record_populated "$path" "$(expected_module_dir "$path")"
    if [ "$update_rc" -ne 0 ]; then
      if [ "$relocated" -eq 1 ]; then
        unknown "git stopped partway through moving '$path' here (its message is above) — do not read or edit it; re-run 'submodule-init.sh $quoted' to finish; if files are in the way, it names them"
      fi
      # Git got no repository, so there is nothing a later run would have to finish.
      [ -f "$(expected_module_dir "$path")/HEAD" ] || finish_populate "$path"
      unknown "git could not populate '$path' (its message is above), so nothing was checked out or repaired — do not read or edit it; inspect this worktree's module directory before retrying"
    fi
    # It can exit 0 having populated NOTHING — observed 2026-07-26 running from a linked superproject
    # worktree while a sibling worktree already held that submodule: git printed `checked out '<sha>'`,
    # exited 0, and left the directory empty. `probe` below verifies ISOLATION, not content, so it
    # passes vacuously on an empty directory and the script reports `isolated ✓` for a submodule that
    # was never checked out. That is fail-open on this script's PRIMARY job, and it is worse than a
    # loud failure: globs into an empty submodule match nothing, so content checks — including the
    # bundled-skill ownership audit AGENTS.md mandates before editing a synced file — pass vacuously
    # instead of erroring. Assert the post-condition: init mode was ASKED to populate, so an empty
    # tree is a FAILURE here, never the legitimate skip `--check` makes of an uninitialised submodule.
    populated=0
    is_populated "$path" || populated=$?
    [ "$populated" -ne 2 ] ||
      unknown "cannot list '$path' after 'git submodule update --init' — do not read or edit it"
    [ "$populated" -eq 0 ] ||
      die "'$path' is STILL EMPTY after 'git submodule update --init' (which exited 0) — do not read or edit it"
    repair "$path"
    # A `.git` entry alone also makes the directory non-empty, so a checkout that wrote its gitdir
    # link and then no files passes the emptiness test above, and `probe` checks isolation, not
    # content. A fresh checkout at its pin has no tracked changes, so any tracked difference means
    # the pinned files are not all here.
    local fresh_status
    fresh_status=$(git --no-replace-objects -C "$path" status --porcelain --untracked-files=no 2>/dev/null) ||
      unknown "could not read the status of freshly populated '$path' — do not read or edit it"
    [ -z "$fresh_status" ] ||
      die "'$path' is INCOMPLETE after 'git submodule update --init': its tracked files do not match the pinned commit — do not read or edit it"
    require_no_hidden_files "$path"
    require_at_pin "$path"
    finish_populate "$path"
  fi
  require_check "repair did not restore isolation for '$path' — do not edit it" \
    "could not verify that '$path' is isolated after repair — do not edit it" \
    probe "$path"
  exec 9>&-
}

# Move an already-populated submodule checkout to the gitlink recorded at the superproject's HEAD.
# Never uses `git submodule update` — that command writes shared `core.worktree` (see header).
advance() {
  local path=${1%/}
  require_registered "$path" advance
  # Before anything is looked at, as in `init_repair_probe`: another run may be working on this checkout.
  lock_submodule "$path"

  local populated=0
  is_populated "$path" || populated=$?
  [ "$populated" -ne 2 ] ||
    unknown "cannot list '$path' — refusing to advance what cannot be seen"
  [ "$populated" -eq 0 ] ||
    die "'$path' is not checked out here — run submodule-init.sh $path to populate it first"

  # Only a plain run checks what an unfinished one still has to: every file in place and no commit left behind.
  local mdir link_dir
  if [ -e "$state_file.unfinished" ]; then
    mdir=$(expected_module_dir "$path")
    link_dir=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null) || link_dir=$mdir
    ! same_dir "$link_dir" "$mdir" ||
      die "an earlier run did not finish populating '$path' — run submodule-init.sh $path to finish it first"
  fi

  # Repair and prove isolation BEFORE any other `git -C "$path"` command touches this checkout.
  # A stale shared `core.worktree` redirects that path at another session's worktree, so running
  # `status`/`rev-parse`/`fetch`/`checkout --detach` first would read — and in the checkout's case
  # WRITE — into that other tree before this function ever repaired the configuration.
  repair "$path"
  require_check "repair did not restore isolation for '$path' — do not edit it" \
    "could not verify that '$path' is isolated — refusing to advance" \
    probe "$path"
  require_check "'$path' origin does not match its registered repository — refusing to advance" \
    "could not read which repository '$path' is — refusing to advance" \
    origin_is_own "$path"

  local status
  status=$(git --no-replace-objects -C "$path" status --porcelain --untracked-files=all 2>/dev/null) ||
    unknown "could not read status for '$path' — refusing to advance"
  if [ -n "$status" ]; then
    die "'$path' has a dirty working tree — commit, stash, or discard local changes before advancing"
  fi

  # `status` cannot see tracked edits hidden by assume-unchanged or skip-worktree. Their presence
  # alone makes detaching unsafe: checkout can carry the invisible bytes onto the target pin.
  local idx_flags
  idx_flags=$(git --no-replace-objects -C "$path" ls-files -v 2>/dev/null) ||
    unknown "could not read index flags for '$path' — refusing to advance"
  if lists_hidden_files <<<"$idx_flags"; then
    die "'$path' has assume-unchanged/skip-worktree files — clear those index flags before advancing"
  fi

  local target head ahead nested_status post_status residue ordinary_residue
  # Superproject HEAD's gitlink for this path — the pin a pin-bump PR just moved.
  # Tell an absent gitlink (a FINDING: .gitmodules registers the path, HEAD does not) from a failed
  # read of HEAD's tree (UNKNOWN). `rev-parse HEAD:<path>` fails the same way for both.
  local entry
  entry=$(git --no-replace-objects ls-tree HEAD -- ":(literal)$path" 2>/dev/null) ||
    unknown "could not read HEAD's tree to find the gitlink for '$path'"
  case "$entry" in
  160000\ commit\ *) ;;
  *) die "no gitlink recorded for '$path' at HEAD, although .gitmodules registers it" ;;
  esac
  target=$(git --no-replace-objects rev-parse "HEAD:$path" 2>/dev/null) ||
    unknown "could not read the gitlink recorded for '$path' at HEAD"
  head=$(git --no-replace-objects -C "$path" rev-parse HEAD) ||
    unknown "could not read HEAD of '$path'"

  if [ "$head" = "$target" ]; then
    warn "$path — already at recorded pin $target; validating checkout state"
  else
    # Ensure the pin object exists locally (a fresh pin bump may not have been fetched into the
    # submodule yet). Prefer fetching the exact SHA; fall back to a plain fetch.
    if ! git --no-replace-objects -C "$path" cat-file -e "${target}^{commit}" 2>/dev/null; then
      keep_lock git --no-replace-objects -C "$path" fetch --quiet origin "$target" 2>/dev/null ||
        keep_lock git --no-replace-objects -C "$path" fetch --quiet origin 2>/dev/null ||
        true
      git --no-replace-objects -C "$path" cat-file -e "${target}^{commit}" 2>/dev/null ||
        unknown "recorded pin $target for '$path' is not available locally — fetch the submodule remote first"
    fi

    # Refuse when the checkout has commits that are not reachable from the new pin: advancing would
    # detach past them and look like a silent discard. Dirty trees are already refused above.
    ahead=$(git --no-replace-objects -C "$path" rev-list --count "${target}..HEAD" 2>/dev/null) ||
      unknown "could not compare '$path' HEAD to recorded pin $target"
    if [ "$ahead" -gt 0 ]; then
      die "'$path' is $ahead commit(s) ahead of the recorded pin — push or otherwise preserve that work before advancing"
    fi

    # Detach onto the recorded pin without `git submodule update` (which rewrites shared core.worktree).
    keep_lock git --no-replace-objects -C "$path" checkout --quiet --no-overwrite-ignore \
      --no-recurse-submodules --detach "$target" ||
      die "failed to check out recorded pin $target in '$path'"
    repair "$path"
    require_check "advance left '$path' unisolated — do not edit it" \
      "could not verify that '$path' is isolated after advancing — do not edit it" \
      probe "$path"
  fi
  nested_status=$(git --no-replace-objects -C "$path" submodule status --recursive 2>/dev/null) ||
    unknown "could not verify nested submodules in '$path' — refusing to report a successful advance"
  if grep -q '^[^ ]' <<<"$nested_status"; then
    die "nested submodule checkout does not match '$path' at $target — advance it separately before use"
  fi
  require_check "nested submodule isolation is broken for '$path' — repair it from its parent before use" \
    "could not verify nested submodule isolation for '$path' — refusing to report a successful advance" \
    probe_nested_checkouts "$path"
  post_status=$(git --no-replace-objects -C "$path" status --porcelain \
    --untracked-files=all --ignore-submodules=none 2>/dev/null) ||
    unknown "could not verify post-advance status for '$path' — refusing to report success"
  if [ -n "$post_status" ]; then
    die "residual files after advancing '$path' to $target — preserve and handle them before use"
  fi
  # Ordinary ignored artifacts are not residue from the pin transition and `--no-overwrite-ignore`
  # already protects any path the target starts tracking. Still detect an embedded repository that
  # the target no longer declares: one force protects it even during a dry run, while two forces
  # reveal it. Comparing the probes distinguishes that hazardous residue from normal caches without
  # deleting either kind, both after a transition and on an already-at-pin retry.
  ordinary_residue=$(git --no-replace-objects -C "$path" clean -nfdx 2>/dev/null) ||
    unknown "could not inspect ignored residue in '$path' — refusing to report success"
  residue=$(git --no-replace-objects -C "$path" clean -nffdx 2>/dev/null) ||
    unknown "could not inspect embedded repository residue in '$path' — refusing to report success"
  if [ "$residue" != "$ordinary_residue" ]; then
    die "embedded repository residue after advancing '$path' to $target — preserve and handle it before use"
  fi
  exec 9>&-
  if [ "$head" = "$target" ]; then
    return 0
  fi
  printf 'submodule-init: %s — advanced to %s\n' "$path" "$target"
}

# Bring every submodule the superproject's move from <from> to HEAD touched onto HEAD's gitlinks —
# the submodule half of landing a worktree on a PR head (monorepo#2833). `git checkout --detach`
# moves only the superproject, and `--recurse-submodules` is unsafe here (see *Git safety*), so this
# composes the modes above per changed gitlink instead:
#   - changed or re-added, populated → `advance` (fetches the pin, refuses dirt and ahead-of-pin work)
#   - added, or changed but not populated here
#                                   → `init_repair_probe` (populates at the pin, repairs, probes),
#                                     because the change under review lives in that checkout — but
#                                     only for a repository in the devantler-tech organisation
#   - removed by the move           → refuse if the directory cannot be listed, still holds the old
#                                     repository, or holds anything HEAD does not track there
# Fails closed: an unreadable <from>, a diff that cannot be read, or any failed step stops the run,
# and a final `submodule status` must show every changed path on HEAD's pin.

# Would populating the submodule at $1 clone a repository inside the portfolio? A PR can register
# any URL in `.gitmodules`, and populating it clones that URL, so an added submodule must name a
# devantler-tech repository before anything contacts it. Spelled literally, as an allow-list: an
# unrecognised spelling, a relative URL or a doubled registration is refused, never guessed at.
sync_url_allowed() {
  local path=$1 rec key value names='' name url configured
  # NUL-separated `key\nvalue` records, so a path containing spaces is compared whole.
  while IFS= read -r -d '' rec; do
    key=${rec%%$'\n'*}
    value=${rec#*$'\n'}
    [ "$value" = "$path" ] && names="${names}${key}"$'\n'
  done < <(git config -z -f .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null)
  [ "$(printf '%s' "$names" | grep -c .)" -eq 1 ] || return 1
  name=${names%$'\n'}
  name=${name#submodule.}
  name=${name%.path}
  url=$(git config -f .gitmodules --get "submodule.$name.url" 2>/dev/null) || return 1
  sync_url_is_portfolio "$url" || return 1
  # `submodule update --init` keeps a URL already recorded in this repository's config rather than
  # re-reading `.gitmodules`, so that recorded value is the one that would really be cloned.
  if configured=$(git config --get "submodule.$name.url" 2>/dev/null); then
    sync_url_is_portfolio "$configured" || return 1
  fi
  # If a deinitialized or re-added submodule retains its repository under .git/modules, `submodule update --init`
  # reuses that repository and fetches its origin remote. Validate that retained module repository's
  # effective fetch URL before initialization touches it.
  local super_common super_git mdir mod_url
  super_common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || git rev-parse --git-dir 2>/dev/null)
  super_git=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null || true)
  for mdir in \
    ${super_common:+"$super_common/modules/$name"} \
    ${super_common:+"$super_common/modules/$path"} \
    ${super_git:+"$super_git/modules/$name"} \
    ${super_git:+"$super_git/modules/$path"}; do
    [ -d "$mdir" ] || continue
    while IFS= read -r mod_url; do
      [ -n "$mod_url" ] || continue
      sync_url_is_portfolio "$mod_url" || return 1
    done < <(git --git-dir="$mdir" config --get-all remote.origin.url 2>/dev/null || true)
  done
  return 0
}

sync_url_is_portfolio() {
  case "$1" in
  git@github.com:devantler-tech/?* | ssh://git@github.com/devantler-tech/?* | https://github.com/devantler-tech/?*)
    case "$1" in
    *..* | *'?'* | *'#'* | *' '*) return 1 ;;
    esac
    return 0
    ;;
  esac
  return 1
}

sync_from() {
  local from=$1 diff_file meta path old_mode new_mode st residue
  local -a changed=() added_paths=() removed_paths=() records=()
  from=$(git --no-replace-objects rev-parse --verify --quiet "${from}^{commit}") ||
    unknown "'$1' is not a commit in this repository — pass the superproject HEAD from before the move"
  # NUL-terminated raw records: a path git would otherwise quote (non-ASCII, tabs, quotes) arrives
  # verbatim, so every check below looks at the real directory.
  diff_file=$(mktemp) || unknown "could not create a temporary file — refusing to sync"
  sync_completed=0
  on_sync_exit() {
    local status=$?
    rm -f "$diff_file"
    if [ "$sync_completed" != 1 ] && [ "$status" = 0 ]; then
      exit 1
    fi
    exit "$status"
  }
  trap on_sync_exit EXIT
  if ! git --no-replace-objects diff-tree -z -r --no-renames --raw "$from" HEAD >"$diff_file"; then
    unknown "could not diff $from..HEAD — refusing to sync"
  fi
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    old_mode=${meta%% *}
    old_mode=${old_mode#:}
    new_mode=$(printf '%s' "$meta" | awk '{print $2}')
    [ "$old_mode" = 160000 ] || [ "$new_mode" = 160000 ] || continue
    records+=("$meta" "$path")
    if [ "$new_mode" = 160000 ]; then
      added_paths+=("$path")
    else
      removed_paths+=("$path")
    fi
  done <"$diff_file"

  local i a_path is_rename cur_dir
  for ((i = 0; i < ${#records[@]}; i += 2)); do
    meta="${records[i]}"
    path="${records[i + 1]}"
    old_mode=${meta%% *}
    old_mode=${old_mode#:}
    new_mode=$(printf '%s' "$meta" | awk '{print $2}')
    if [ "$new_mode" != 160000 ]; then
      # If this removed path is filesystem-equivalent to an added submodule (case-only rename on
      # a case-insensitive filesystem), the checkout belongs to the new submodule and is not residue.
      is_rename=0
      for a_path in "${added_paths[@]+"${added_paths[@]}"}"; do
        if same_dir "$path" "$a_path"; then
          is_rename=1
          break
        fi
      done
      if [ "$is_rename" -eq 1 ]; then
        printf 'submodule-init: %s — renamed to %s at HEAD\n' "$path" "$a_path"
        continue
      fi

      # Check all ancestor components of $path. An unsearchable ancestor conceals everything below it.
      cur_dir="${path%/*}"
      while [ "$cur_dir" != "$path" ] && [ -n "$cur_dir" ] && [ "$cur_dir" != "." ]; do
        if [ -e "$cur_dir" ] && { ! ls -A "$cur_dir" >/dev/null 2>&1 || { [ -d "$cur_dir" ] && [ ! -x "$cur_dir" ]; }; }; then
          unknown "cannot inspect '$path', which is no longer a submodule at HEAD — refusing to report it clean"
        fi
        if [ "$cur_dir" = "${cur_dir%/*}" ]; then
          break
        fi
        cur_dir="${cur_dir%/*}"
      done

      # A directory that cannot be listed, or listed but not searched, is unexamined — never "nothing
      # left behind". A replacement symlink at HEAD is inspected as a link directly; dereferencing it
      # would inspect its target rather than the removed path.
      if [ ! -L "$path" ]; then
        if [ -e "$path" ] && { ! ls -A "$path" >/dev/null 2>&1 || { [ -d "$path" ] && [ ! -x "$path" ]; }; }; then
          unknown "cannot inspect '$path', which is no longer a submodule at HEAD — refusing to report it clean"
        fi

        # A dangling symlink at .git is missed by [ -e "$path/.git" ] and ignored by git status,
        # but still represents repository residue.
        if [ -e "$path/.git" ] || [ -L "$path/.git" ]; then
          die "'$path' is no longer a submodule at HEAD but still holds its old repository — preserve or remove it before evaluating this tree"
        fi
      fi

      # Anything there that HEAD does not track — untracked or ignored — is residue, including
      # beside the files of a tracked directory that replaced the gitlink.
      if ! residue=$(git --no-replace-objects status --porcelain --untracked-files=all --ignored \
        -- ":(literal)$path" 2>/dev/null); then
        unknown "could not read the status of '$path', which is no longer a submodule at HEAD — refusing to report it clean"
      fi
      if [ -n "$residue" ]; then
        die "'$path' is no longer a submodule at HEAD but still holds content HEAD does not track — preserve or remove it before evaluating this tree"
      fi
      printf 'submodule-init: %s — removed at HEAD, nothing left behind\n' "$path"
      continue
    fi
    changed+=("$path")
    # A populated checkout moves with `advance` whether the gitlink changed or was re-added: `init`
    # only repairs a populated tree and would leave it on its old commit.
    if is_populated "$path"; then
      advance "$path"
    else
      if ! sync_url_allowed "$path"; then
        die "'$path' is registered to a repository outside devantler-tech (or to one this check cannot read) — refusing to clone it"
      fi
      init_repair_probe "$path"
    fi
  done <"$diff_file"
  for path in "${changed[@]+"${changed[@]}"}"; do
    st=$(git --no-replace-objects submodule status -- ":(literal)$path" 2>/dev/null) ||
      unknown "could not read submodule status for '$path' after syncing"
    case "$st" in
    ' '*) ;;
    *) die "'$path' is not on HEAD's recorded pin after syncing ($st)" ;;
    esac
  done
  printf 'submodule-init: submodules in sync with HEAD (changes since %s)\n' "$from"
  sync_completed=1
  rm -f "$diff_file"
  trap - EXIT
}

# Stop here when SOURCED, so the self-test can exercise the path-comparison helpers directly. The
# case-only false positive `same_dir` fixes needs a case-insensitive volume, so an end-to-end
# reproduction cannot run on the filesystem CI uses — unit-testing the comparison itself is what
# gives the fix coverage on every platform.
#
# This sits ABOVE every top-level side effect below deliberately: sourcing must not `cd` the caller,
# turn on `errexit`/`pipefail` in the caller's shell, or — from a non-git directory — `die` and take
# the caller's shell down with it. Definitions above are all this needs to export.
#
# In bash, `(return 0 2>/dev/null)` succeeds only when the file is being sourced (the subshell is what
# makes it work); executed, `return` outside a function fails. This idiom is bash-specific — fine
# here, since the shebang pins bash and CI runs the tests under bash.
(return 0 2>/dev/null) && return 0

# NEVER compute a submodule's gitdir — ask git. Run from a linked superproject worktree (the documented
# execution model for agent runs), git puts each submodule's gitdir under
# `.git/worktrees/<super-wt>/modules/<path>`, NOT under `.git/modules/<path>` — and that is where the
# stray `core.worktree` lands too. Any assumed path is wrong exactly where this script matters most.
super_root=$(git rev-parse --show-toplevel) || unknown 'not inside a git repository'
cd "$super_root"

[ $# -gt 0 ] || unknown 'usage: submodule-init.sh <submodule-path>... | --all | --check | --advance <path> | --sync <from-sha>'

gitmodules_enumerable ||
  unknown "cannot read '$super_root/.gitmodules' — refusing to report on submodules it may register"

case "$1" in
# NON-DESTRUCTIVE probe (see the header note): never touches content or other sessions' trees, but
# not strictly read-only — `probe` adds/removes its own throwaway worktree. It must NOT repair
# first: a check that fixes what it is checking can never fail.
--check)
  broken=0
  unverified=0
  # A list that could not be read whole examined nothing, so it must never reach the success below.
  load_initialised_paths ||
    unknown 'cannot list the submodules to check (the read above failed) — nothing was concluded about any of them; re-run before editing them'
  for path in ${initialised[@]+"${initialised[@]}"}; do
    res=0
    probe "$path" || res=$?
    case "$res" in
    0) ;;
    1) broken=1 ;;
    *) unverified=1 ;;
    esac
  done
  # A confirmed break outranks a submodule that could not be read: both are reported above.
  [ "$broken" -eq 0 ] ||
    die 'one or more submodules are NOT isolated — run submodule-init.sh <path> to repair before editing them'
  [ "$unverified" -eq 0 ] ||
    unknown 'one or more submodules could not be verified (a failed read, reported above) — nothing was concluded about them; resolve the read and re-run before editing them'
  ;;
--all)
  load_registered_paths ||
    unknown 'cannot list the submodules to initialise (the read above failed) — none was initialised; re-run'
  # The word list is expanded once, before the loop, so each path's own registration read (which
  # reloads `registered_paths`) cannot change what is iterated.
  for path in ${registered_paths[@]+"${registered_paths[@]}"}; do init_repair_probe "$path"; done
  ;;
--advance)
  [ $# -eq 2 ] || unknown 'usage: submodule-init.sh --advance <submodule-path>'
  advance "$(normalize_path "$2")"
  ;;
--sync)
  [ $# -eq 2 ] || unknown 'usage: submodule-init.sh --sync <from-sha>'
  sync_from "$2"
  ;;
*)
  for path in "$@"; do init_repair_probe "$(normalize_path "$path")"; done
  ;;
esac
