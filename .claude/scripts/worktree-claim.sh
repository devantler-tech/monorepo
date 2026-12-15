#!/usr/bin/env bash
# worktree-claim.sh — own a per-run worktree so a sibling cannot squat it unseen.
#
# WHY THIS EXISTS (monorepo#2284)
#   The claim protocol covers the issue (assignee), the branch (pushed ref), and
#   the PR. A worktree directory is claimed by nothing. Two consecutive ticks
#   lost validated work because a sibling edited files inside a worktree this
#   session created while every GitHub-side claim signal read clean — the
#   collision surfaced only as "File has been modified since read" after work
#   was already underway.
#
#   This helper atomically acquires an ownership marker when creating or
#   entering a worktree. A live foreign marker is treated like a live issue
#   claim: pick another lane. Markers expire after ~2 hours so a crashed
#   session parks nothing permanently (same window as issue claims).
#
#   A marker is only written by writers that call this helper; a harness
#   per-session worktree never has one. So a worktree WITHOUT a marker is free
#   only when no process outside the caller's own process chain has its working
#   directory inside it (monorepo#2724). lsof answers that; when it cannot, the
#   claim fails closed.
#
# USAGE
#   .claude/scripts/worktree-claim.sh add  <repo_path> <worktree_path> <branch> <owner-token>
#       Create the worktree and write the marker. <branch> is created when it does not exist;
#       when it already exists — locally, or only on origin, as an open PR's branch does — the
#       worktree attaches to it at that branch's tip instead of forking a new one.
#       A relative worktree_path is resolved from repo_path.
#   .claude/scripts/worktree-claim.sh check <worktree_path> <my-owner-token>
#       Read-only diagnostic: exit 0 if free / mine / expired; exit 3 if a live
#       foreign claim exists or an unmarked worktree has a live process inside it.
#       This does not reserve the worktree.
#   .claude/scripts/worktree-claim.sh acquire <worktree_path> <owner-token>
#       Atomically acquire a free/expired worktree or renew the current owner's
#       lease. Exit 3 without changing the marker when another live owner wins
#       or an unmarked worktree has a live process inside it.
#   .claude/scripts/worktree-claim.sh acquire <worktree_path> <owner-token> --serves <owner>/<repo>#<n>
#       The same, and the claim also names a pull request this worktree works on. Use it when
#       the worktree's branch is not that pull request's head branch: pr-worktree-holder.sh matches
#       a checkout to a pull request by its head branch, and by nothing else unless the claim
#       names it (monorepo#3987). Repeat the call to name another pull request. A renewal by the
#       same owner keeps the names; a claim that passes to another owner starts with none.
#   .claude/scripts/worktree-claim.sh mark  <worktree_path> <owner-token>
#       Compatibility alias for `acquire`.
#
# MARKER
#   Path: <worktree>/.claude-worktree-owner  (gitignored locally by agents; never
#   staged — it is session state, not product content).
#   Format (KEY=value, one to a line):
#     owner=<slug>
#     created_at=<ISO-8601 UTC, e.g. 2026-07-21T07:40:00Z>
#     serves=<owner>/<repo>#<n>   (optional, one line for each pull request named)
#
# EXIT CODES
#   0  success / free-or-mine-or-expired
#   1  usage / argument error
#   2  git or filesystem failure, or lsof could not tell whether an unmarked
#      worktree is in use
#   3  live foreign claim or live unmarked occupant (check or acquire mode)

set -euo pipefail
# A caller such as a git hook can export these, and they override the path every `git -C` here is given.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX GIT_NAMESPACE

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=worktree-claim-lib.shlib
. "$SCRIPT_DIR/worktree-claim-lib.shlib" || {
  echo "worktree-claim: cannot load shared claim protocol" >&2
  exit 2
}
# The shared branch-operation lock (monorepo#2209) is what serialises worktree creation against
# local branch cleanup. `add` is the MANDATED creation path, so it has to take that lock itself —
# a wrapper only the unmandated callers use leaves the race open on the path everything actually
# takes, which is where cleanup's occupancy check can pass and delete the ref mid-checkout.
# shellcheck source=branch-op-lock.sh
. "$SCRIPT_DIR/branch-op-lock.sh" || {
  echo "worktree-claim: cannot load the branch-operation lock" >&2
  exit 2
}

usage() {
  cat >&2 <<'EOF'
usage:
  worktree-claim.sh add   <repo_path> <worktree_path> <branch> <owner-token>
  worktree-claim.sh check <worktree_path> <my-owner-token>
  worktree-claim.sh acquire <worktree_path> <owner-token> [--serves <owner>/<repo>#<n>]
  worktree-claim.sh mark  <worktree_path> <owner-token>
EOF
  exit 1
}

fail() {
  echo "worktree-claim: $*" >&2
  exit 2
}

write_marker() {
  local wt="$1" owner="$2" serves="${3:-}" named
  local marker="$wt/$WORKTREE_CLAIM_MARKER_NAME"
  # Atomic-ish write: temp then mv, so a concurrent reader never sees a half
  # file. Do not stage this path — it is per-session state.
  local tmp
  tmp="$(mktemp "$wt/.claude-worktree-owner.XXXXXX")"
  {
    printf 'owner=%s\ncreated_at=%s\n' "$owner" "$(worktree_claim_utc_now)"
    # One line for each pull request named, in the order they were named.
    while IFS= read -r named; do
      [ -z "$named" ] || printf 'serves=%s\n' "$named"
    done <<<"$serves"
  } >"$tmp"
  mv -f "$tmp" "$marker"
}

# `add` arms these before it creates the worktree, and keeps them until it owns that worktree, so any
# exit in between (the origin check refusing it, a failed claim, an error, a signal) takes back what `add`
# created. Only what the note records counts: it is written under the branch-operation lock once the
# creation step has finished, however it ended, so a path something else created is never removed.
# Removal is forced, because a post-checkout hook can leave files in the new worktree that would stop a
# plain `worktree remove`. The branch is removed only when `add` created it, and only while it still
# points where `add` left it; that holds even when git was stopped before it made the worktree.
PENDING_REPO=""
PENDING_WT=""
PENDING_BRANCH=""
PENDING_OWNER=""
PENDING_NOTE=""
# discard_pending_worktree runs that rollback from the note, once, and reports what it removed.
discard_pending_worktree() {
  [ -n "$PENDING_NOTE" ] || return 0
  local repo="$PENDING_REPO" wt="$PENDING_WT" branch="$PENDING_BRANCH" owner="$PENDING_OWNER"
  local note="$PENDING_NOTE" created="" oid="" what rc=0
  PENDING_NOTE=""
  if [ -r "$note" ]; then
    { IFS= read -r created || true; IFS= read -r oid || true; } <"$note"
  fi
  rm -f "$note"
  [ "$created" = "created" ] || [ -n "$oid" ] || return 0
  if [ "$created" = "created" ]; then
    what="the unclaimed new worktree $wt${oid:+ and its new branch $branch}"
  else
    what="the new branch $branch"
  fi
  branch_op_lock_run "$repo" --timeout-sec "${BRANCH_OP_LOCK_TIMEOUT_SEC:-120}" -- \
    remove_new_worktree "$repo" "$wt" "$branch" "$oid" "$created" "$owner" || rc=$?
  case "$rc" in
    0) echo "worktree-claim: removed $what" >&2 ;;
    5) echo "worktree-claim: left $wt in place with its branch $branch: another session claimed it first" >&2 ;;
    *) echo "worktree-claim: could not remove $what; remove it before reusing $branch" >&2 ;;
  esac
}
# remove_new_worktree removes <wt> when the note says `add` created it, then the branch `add` created
# while it still points at <oid>. It holds the worktree's ownership lock while it reads the marker and
# removes the tree, and returns 5 without removing anything when a marker names another owner: a
# concurrent `acquire` can claim the tree between its creation and `add`'s own claim.
remove_new_worktree() {
  local repo="$1" wt="$2" branch="$3" oid="$4" created="$5" owner="$6" wt_phys=""
  if [ "$created" = "created" ]; then
    # A tree that no longer exists cannot be claimed, and git can still remove its record.
    if [ -d "$wt" ]; then
      wt_phys="$(cd "$wt" && pwd -P)" || return 1
      worktree_claim_lock_acquire "$wt_phys" || return 1
      read_marker "$wt_phys/$WORKTREE_CLAIM_MARKER_NAME"
      if [ -n "$MARKER_OWNER" ] && [ "$MARKER_OWNER" != "$owner" ]; then
        worktree_claim_lock_release || true
        return 5
      fi
    fi
    if ! git -C "$repo" worktree remove --force "$wt"; then
      [ -z "$wt_phys" ] || worktree_claim_lock_release || true
      return 1
    fi
    # Removing the linked worktree deleted its private refs, the lock among them.
    [ -z "$wt_phys" ] || worktree_claim_lock_forget
  elif [ -e "$wt" ]; then
    # Something add did not record as its worktree is at <wt>, and the branch may be checked out there.
    return 1
  fi
  [ -z "$oid" ] || git -C "$repo" update-ref -d "refs/heads/$branch" "$oid"
}

# Bash 3.2 reports a `set -u` abort to an EXIT trap as status 0, and this trap's own cleanup then
# becomes the script's status. Completion is recorded explicitly, so reaching a verdict is the only
# way a zero status leaves this script; an abort reports exit 2, the code for a failure that
# determined nothing (monorepo#3414).
worktree_claim_finished=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
worktree_claim_exit() {
  local rc=$?
  worktree_claim_lock_release >/dev/null 2>&1 || true
  discard_pending_worktree
  if [ "$worktree_claim_finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "worktree-claim: aborted before finishing; reporting failure rather than a clean pass" >&2
    rc=2
  fi
  exit "$rc"
}
trap worktree_claim_exit EXIT
trap 'exit 2' HUP INT TERM

acquire_lock() {
  local wt=$1 rc=0
  worktree_claim_lock_acquire "$wt" || rc=$?
  case "$rc" in
    0) ;;
    1) fail "timed out waiting for ownership lock: $wt" ;;
    *) fail "malformed, unreadable, or unavailable ownership lock: $wt" ;;
  esac
  [ "$WORKTREE_CLAIM_LOCK_RECOVERED" -eq 1 ] &&
    echo "worktree-claim: recovered stale ownership lock: $WORKTREE_CLAIM_LOCK_REF" >&2
  return 0
}

release_lock() {
  local ref=${WORKTREE_CLAIM_LOCK_REF:-unknown}
  worktree_claim_lock_release || fail "ownership lock changed owner before release: $ref"
}

# Ignore ownership metadata in the target repository. Resolve its exclude file
# absolutely so a relative Git metadata path cannot be applied to the caller.
ignore_marker() {
  local wt="$1"
  local exclude
  exclude="$(git -C "$wt" rev-parse --path-format=absolute --git-path info/exclude)" ||
    fail "cannot resolve git exclude file for worktree: $wt"
  mkdir -p "$(dirname "$exclude")"
  if ! grep -qxF "/$WORKTREE_CLAIM_MARKER_NAME*" "$exclude" 2>/dev/null; then
    if [ -s "$exclude" ] && [ -n "$(tail -c 1 "$exclude")" ]; then
      printf '\n' >>"$exclude"
    fi
    printf '/%s*\n' "$WORKTREE_CLAIM_MARKER_NAME" >>"$exclude"
  fi
}

read_marker() {
  # Sets MARKER_OWNER, MARKER_CREATED_AT and MARKER_SERVES (one pull request to a line) from the
  # file, or leaves them empty.
  local marker="$1"
  MARKER_OWNER=""
  MARKER_CREATED_AT=""
  MARKER_SERVES=""
  [ -f "$marker" ] || return 0
  # shellcheck disable=SC2034
  while IFS='=' read -r key val; do
    case "$key" in
      owner) MARKER_OWNER="$val" ;;
      created_at) MARKER_CREATED_AT="$val" ;;
      serves) MARKER_SERVES="${MARKER_SERVES}${val}"$'\n' ;;
    esac
  done <"$marker"
}

# self_and_ancestors prints this process and each of its ancestors, one pid per line. The caller's
# shell and session sit in this chain and often have the worktree as their own working directory, so
# counting them would make a session stand down from its own tree. An unreadable parent ends the walk
# early, which can only make the check stricter.
self_and_ancestors() {
  local pid=$$ parent hops=0
  while [ "$hops" -lt 64 ]; do
    printf '%s\n' "$pid"
    parent="$(ps -o ppid= -p "$pid" 2>/dev/null)" || break
    parent="${parent//[[:space:]]/}"
    case "$parent" in
      '' | *[!0-9]* | 0 | "$pid") break ;;
    esac
    pid=$parent
    hops=$((hops + 1))
  done
}

# worktree_occupant prints the pid of a process outside this caller's own chain whose working
# directory is the worktree or anything below it. Returns 0 when there is one, 1 when the tree is
# idle, and 2 when that cannot be told: lsof missing, failing, or listing nothing. A partial listing
# reads exactly like an idle system, so a nonzero lsof status is never trusted. Entries whose working
# directory lsof cannot read belong to processes this user cannot inspect and are skipped, as
# worktree-cleanup.sh does.
worktree_occupant() {
  local target=$1 raw rc=0 line pid="" cwd self
  command -v lsof >/dev/null 2>&1 || return 2
  # Run from `/` so neither this substitution nor lsof itself lists the target as its directory.
  raw="$(cd / && lsof -a -d cwd -F pn 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] && [ -n "$raw" ] || return 2
  self=$'\n'"$(self_and_ancestors)"$'\n'
  while IFS= read -r line; do
    case "$line" in
      p*) pid=${line#p} ;;
      n*)
        cwd=${line#n}
        [ "$cwd" = "$target" ] || [ "${cwd#"$target"/}" != "$cwd" ] || continue
        case "$self" in
          *$'\n'"$pid"$'\n'*) ;;
          *)
            printf '%s\n' "$pid"
            return 0
            ;;
        esac
        ;;
    esac
  done <<<"$raw"
  return 1
}

# unmarked_tree_is_idle returns 0 when no other process is working inside the resolved worktree and 1
# when one is, after saying so. It exits 2 when lsof cannot tell, because an unknown is never free.
unmarked_tree_is_idle() {
  local wt=$1 occupant rc=0
  occupant="$(worktree_occupant "$wt")" || rc=$?
  case "$rc" in
    0)
      echo "worktree-claim: LIVE unmarked occupant pid=$occupant is working in $wt — stand down" >&2
      return 1
      ;;
    1) return 0 ;;
    *) fail "cannot tell whether a process is working in unmarked worktree $wt (lsof missing, failed, or listed nothing) — stand down; a worktree created with \`worktree-claim.sh add\` carries a marker and needs no process check" ;;
  esac
}

cmd_acquire() {
  # "fresh" is passed only by `add`, whose tree was created by this invocation, so nothing can be
  # working in it yet and the process check is skipped.
  local wt="$1" owner="$2" fresh="${3:-}" serves="${4:-}" kept=""
  [ -d "$wt" ] || fail "worktree path is not a directory: $wt"
  [ -n "$owner" ] || usage
  # owner/repo#number, in the characters a repository name can hold. Refused before anything is
  # written: pr-worktree-holder.sh answers unknown for every pull request when it meets any other shape.
  local serves_re='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+$'
  if [ -n "$serves" ] && ! [[ "$serves" =~ $serves_re ]]; then
    echo "worktree-claim: --serves takes <owner>/<repo>#<n>, got: $serves" >&2
    usage
  fi
  [ "$fresh" = "fresh" ] || refuse_symlinked_submodule_path "$wt"
  local given="$wt"
  wt="$(cd "$wt" && pwd -P)" || fail "cannot resolve worktree path: $wt"
  [ "$wt" -ef "$given" ] || refuse_other_directory worktree "$given" "$wt"
  # An existing submodule worktree must pass the same origin check `add` applies to the worktree it creates.
  [ "$fresh" = "fresh" ] || refuse_foreign_submodule_origin "$wt"
  acquire_lock "$wt"
  ignore_marker "$wt"
  local marker="$wt/$WORKTREE_CLAIM_MARKER_NAME" action="acquired"
  read_marker "$marker"
  if [ ! -e "$marker" ] && [ "$fresh" != "fresh" ] && ! unmarked_tree_is_idle "$wt"; then
    release_lock
    exit 3
  fi
  if [ -e "$marker" ]; then
    if [ -z "${MARKER_OWNER:-}" ] || [ -z "${MARKER_CREATED_AT:-}" ]; then
      fail "malformed ownership marker (owner and created_at are required): $marker"
    fi
    if [ "$MARKER_OWNER" = "$owner" ]; then
      action="renewed"
      # A renewal keeps the pull requests the claim already names.
      kept="$MARKER_SERVES"
    else
      local created_epoch now_epoch age
      created_epoch="$(worktree_claim_iso_to_epoch "$MARKER_CREATED_AT")" ||
        fail "unparseable ownership marker timestamp: $MARKER_CREATED_AT"
      now_epoch="$(date -u +%s)"
      age=$((now_epoch - created_epoch))
      if [ "$age" -lt "$WORKTREE_CLAIM_TTL_SECS" ]; then
        echo "worktree-claim: LIVE foreign claim owner=$MARKER_OWNER created_at=$MARKER_CREATED_AT age=${age}s — stand down" >&2
        release_lock
        exit 3
      fi
      action="transferred expired claim"
    fi
  fi
  if [ -n "$serves" ]; then
    case $'\n'"$kept" in
      *$'\n'"$serves"$'\n'*) ;;
      *) kept="${kept}${serves}"$'\n' ;;
    esac
  fi
  write_marker "$wt" "$owner" "$kept"
  release_lock
  echo "worktree-claim: $action $wt owner=$owner"
}

cmd_mark() {
  cmd_acquire "$1" "$2"
}

# add_worktree_on places the worktree on <branch>, creating that branch only when it does not already
# exist. Rung 1 of the work-selection ladder is "finish an open PR", whose branch necessarily predates
# the worktree, so a hardcoded `-b` made the mandated claim helper unusable for the single most common
# case: it exited 2 with `a branch named '<x>' already exists`, and the caller then improvised a bare
# `git worktree add` that writes NO ownership marker (monorepo#2776).
#
# The remote arm is the one that has to be right rather than merely working. On a fresh checkout an
# open PR's branch has no local ref, so `-b` SUCCEEDS and silently forks the PR from local HEAD — a
# worktree that looks correct, carries none of the PR's commits, and would revert it under a plausible
# diff. Attaching to the fetched remote tip is what makes "resume the PR" mean the PR.
# warn_if_local_branch_is_behind reports that an existing local branch trails origin, so attaching to
# it does not silently target an obsolete head. Advisory like every other remote call here: it never
# decides whether `add` succeeds, and it stays SILENT unless it can positively show the branch is
# behind — a warning that fires on every ordinary attach is trained away as noise.
warn_if_local_branch_is_behind() {
  local repo="$1" branch="$2" wt="$3" behind="" fetch_rc=0

  git -C "$repo" remote get-url origin >/dev/null 2>&1 || return 0
  # KEEP the fetch's status. Discarding it with `|| true` is what made the silent case unsafe: on a
  # failed or timed-out refresh the comparison below runs against whatever the last successful fetch
  # left behind, so a local ref equal to that obsolete cache counts 0 and the function reports
  # nothing — indistinguishable from a genuinely current branch. `behind=0` is only meaningful when
  # the ref it was measured against was actually refreshed.
  bounded_remote "$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS" \
    git -C "$repo" fetch --quiet origin \
    "+refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null || fetch_rc=$?
  # Same reasoning as the zero-answer arm below, which is why it cannot be a bare `return 0`: with no
  # tracking ref at all there is nothing to measure, and silence is the output that MEANS "current".
  # A failed refresh is the case where that silence is a lie — and it is the common one here, since
  # resuming an open PR on a fresh checkout is exactly "no cached ref".
  if ! git -C "$repo" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    if [ "$fetch_rc" -ne 0 ]; then
      base_freshness_unknown "origin/$branch (refresh failed)"
    fi
    return 0
  fi

  # Count only commits origin has that the local ref lacks. A branch that is merely AHEAD is ordinary
  # unpushed work and says nothing about staleness.
  behind="$(git -C "$repo" rev-list --count "refs/heads/$branch..refs/remotes/origin/$branch" 2>/dev/null)" || return 0
  case "$behind" in
    '' | 0)
      # Only the ZERO answer is uninformative here, and only when the refresh failed; say so instead
      # of returning the silence that means "current". (The non-zero answer has its own failed-refresh
      # arm below — it is reportable, but not as verified origin state.)
      #
      # Spelled as an `if`, not `[ ... ] && cmd`: under `set -e` that AND-list exits non-zero whenever
      # the test is FALSE, and a standalone list in statement position is not an exempt context — so
      # the common case (refresh succeeded) would abort the claim.
      if [ "$fetch_rc" -ne 0 ]; then
        base_freshness_unknown "origin/$branch (refresh failed)"
      fi
      return 0
      ;;
  esac

  # A count is only origin's state when the ref it was measured against was actually refreshed. On a
  # FAILED refresh the cached ref is whatever the last successful fetch wrote, so those commits may
  # have been force-pushed away or the branch deleted outright — in which case origin does not carry
  # them at all. Report the count (it is still the best available signal) but never as origin's
  # current state, and withhold the fast-forward hint: `merge --ff-only origin/<branch>` against a
  # dropped branch resurrects work that no longer exists there, which is worse than no hint.
  if [ "$fetch_rc" -ne 0 ]; then
    # The caveat rides on the SAME line as the count, not a continuation line: an operator who reads
    # only the headline must not carry away a number that reads as origin's verified state.
    echo "worktree-claim: NOTE local '$branch' is $behind commit(s) behind the CACHED origin/$branch — UNVERIFIED" >&2
    echo "worktree-claim:      (the refresh FAILED). Origin may have moved past it, force-pushed over" >&2
    echo "worktree-claim:      it, or dropped the branch. Re-fetch and confirm origin still has these" >&2
    echo "worktree-claim:      commits before reconciling." >&2
    return 0
  fi

  echo "worktree-claim: NOTE local '$branch' is $behind commit(s) behind origin — attaching to the" >&2
  echo "worktree-claim:      LOCAL ref, so this worktree does not carry origin's newer commits." >&2
  # The remediation must MOVE something. `fetch` was already run above and only updates
  # refs/remotes/origin/<branch>, so printing it advertises a command this function has just
  # executed and which leaves the worktree exactly as stale — the operator follows the hint,
  # observes nothing change, and learns to distrust the warning. Name the fast-forward in the
  # WORKTREE, which is where the branch is now checked out and the only place HEAD can advance.
  # `--ff-only` is deliberate: it advances the clean case and REFUSES a diverged branch rather than
  # writing a merge commit nobody asked for, which is the same reason `add` never moves the ref
  # itself.
  echo "worktree-claim:      Reconcile before working:  git -C $(shquote "$wt") merge --ff-only $(shquote "origin/$branch")" >&2
  return 0
}

# add_worktree_noting_new_branch runs add_worktree_on and records in <note> what it left behind, whether
# or not it succeeded: `created` when <wt> is now a worktree of <repo>, and the new branch's object id when
# <branch> did not exist before. git keeps both when only a post-checkout hook fails, and a signal to the
# whole process group can land after git finishes but before the note is written, so the record comes
# from the repository's state rather than the exit status, and a signal waits until it is written. It runs
# under the branch-operation lock, in its subshell, so no cooperating operation creates the branch or
# path meanwhile and the signal trap it sets goes no further.
add_worktree_noting_new_branch() {
  local repo="$1" wt="$2" branch="$3" note="$4" existed=0 oid="" created="" rc=0 signalled=0
  trap 'signalled=1' HUP INT TERM
  [ ! -e "$wt" ] || return 1
  if git -C "$repo" show-ref --verify --quiet "refs/heads/$branch"; then
    existed=1
  fi
  # A signal before the creation starts means nothing here is ours; the note stays empty.
  [ "$signalled" -eq 0 ] || return 2
  add_worktree_on "$repo" "$wt" "$branch" || rc=$?
  if [ "$rc" -eq 0 ] || worktree_registered "$repo" "$wt"; then
    created="created"
  fi
  [ "$existed" -eq 1 ] || oid="$(git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" || true)"
  printf '%s\n%s\n' "$created" "$oid" >"$note"
  [ "$signalled" -eq 0 ] || return 2
  return "$rc"
}

# worktree_registered succeeds when git lists <wt> among <repo>'s worktrees, even after something
# deleted its directory: git keeps that record until it is pruned.
worktree_registered() {
  local repo="$1" wt="$2" wt_phys entry
  wt_phys="$(physical_path "$wt" 2>/dev/null)" || return 1
  [ -n "$wt_phys" ] || return 1
  while IFS= read -r -d '' entry; do
    case "$entry" in
      "worktree "?*) [ "$(physical_path "${entry#worktree }" 2>/dev/null)" != "$wt_phys" ] || return 0 ;;
    esac
  done < <(git -C "$repo" worktree list --porcelain -z 2>/dev/null)
  return 1
}

add_worktree_on() {
  local repo="$1" wt="$2" branch="$3" pinned_tip=""

  if git -C "$repo" show-ref --verify --quiet "refs/heads/$branch"; then
    # Local branch exists: attach to it. git still refuses if it is checked out in another worktree,
    # which is the single-checkout rule doing its job — never bypass it.
    #
    # But a local ref left by an earlier run can sit far behind origin, and attaching silently is how
    # a worktree once came up 56 commits behind its own PR — work targets an obsolete head and only
    # the push reveals it, by which time the build is spent. Say so. The branch is NOT moved: a
    # fast-forward here would be a mutation of existing local state, and a diverged branch could be
    # carrying commits that exist nowhere else.
    warn_if_local_branch_is_behind "$repo" "$branch" "$wt"
    git -C "$repo" worktree add "$wt" "$branch"
    return
  fi

  # No local branch. `no tracking ref` is NOT proof the branch is new — it equally means the fetch
  # never answered, and a failed fetch leaves refs/remotes/origin/<branch> untouched. Creating from
  # HEAD on that reading is the silent fork this function exists to prevent, and it is reachable on a
  # mere TIMEOUT of the bounded call, where the network is fine again seconds later and the run does
  # go on to push. So classify the remote before deciding, rather than inferring from absence.
  #
  # A repo with no origin is checked first and separately: nothing can host the branch there, so
  # creating it is correct — and `ls-remote` cannot distinguish that from an unreachable remote,
  # since both exit 128.
  if ! git -C "$repo" remote get-url origin >/dev/null 2>&1; then
    git -C "$repo" worktree add -b "$branch" "$wt"
    return
  fi

  # `--exit-code` is the discriminator: 0 = the branch exists on origin, 2 = origin answered and does
  # not have it, anything else = we could not ask (transport, auth, timeout).
  # Keep the OUTPUT, not just the exit code: `ls-remote` prints `<sha>\t<ref>`, so the answer that
  # tells us the branch exists also tells us origin's true tip. That is the only freshness reference
  # available when the fetch below fails, and discarding it is what let a stale cached ref attach
  # silently.
  local ls_rc=0 ls_out="" remote_tip=""
  ls_out="$(bounded_remote "$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS" \
    git -C "$repo" ls-remote --exit-code --heads origin "refs/heads/$branch" 2>/dev/null)" || ls_rc=$?
  remote_tip="${ls_out%%[![:xdigit:]]*}"

  case "$ls_rc" in
    0)
      # Exists on origin. Refresh the tracking ref so we attach to the CURRENT tip rather than a
      # stale one, then attach. A fetch failure here still leaves a usable lineage below.
      #
      # KEEP the status. A SUCCESSFUL fetch is itself the freshness proof — it wrote the ref from
      # origin just now — so it must outrank the `ls-remote` snapshot taken moments earlier. Judging
      # freshness by comparing the two instead reports a false "could not refresh / STALE" whenever
      # origin advanced between the two calls: the fetch retrieved the NEWER tip, the worktree
      # attached to it, and the operator was told to re-fetch something already current.
      local fetch_rc=0
      bounded_remote "$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS" \
        git -C "$repo" fetch --quiet origin \
        "+refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null || fetch_rc=$?
      # The fetch is advisory, but the attach below is NOT: it names `origin/$branch`, so if the
      # fetch failed and nothing cached that ref, `worktree add --track` dies on
      # `invalid reference` and `add` FAILS — remote state deciding whether `add` succeeds, which
      # is the property the `*)` arm below is written to preserve. `ls-remote` succeeding and the
      # fetch failing is not exotic: `bounded_remote` gives the fetch a short timeout, so a merely
      # SLOW remote trips it while the network is fine, and a branch this checkout has never
      # fetched has no cached ref to fall back on — exactly the resume-an-open-PR case `add` gained
      # this arm for.
      if ! git -C "$repo" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        # We KNOW the branch exists on origin (ls-remote said so) and we could not retrieve it, so
        # creating it locally forks a real PR branch. Say that precisely rather than reusing the
        # `*)` wording, which reports the opposite situation (origin unreachable, existence
        # unknown). The claim protocol compares the remote tip by SHA before pushing, so the fork
        # is caught there — the same safety net the `*)` arm relies on.
        echo "worktree-claim: NOTE '$branch' EXISTS on origin but could not be fetched; creating it" >&2
        echo "worktree-claim:      locally from HEAD — this is a FORK, not a resume. Re-fetch and" >&2
        echo "worktree-claim:      reset onto origin/$branch before committing or pushing." >&2
        git -C "$repo" worktree add -b "$branch" "$wt"
        return
      fi
      # A cached ref EXISTS — but existence is not freshness. Only a FAILED fetch leaves that in
      # doubt: the ref is then whatever the last successful fetch wrote, and attaching to it resumes
      # the PR at an obsolete head. `ls-remote` already told us origin's tip, so compare and say so
      # when they differ. Advisory like everything else here: it never decides whether `add`
      # succeeds. After a successful fetch there is nothing to compare — the ref IS origin's tip.
      local cached_tip=""
      cached_tip="$(git -C "$repo" rev-parse --verify --quiet "refs/remotes/origin/$branch")" || cached_tip=""
      if [ "$fetch_rc" -ne 0 ] && [ -n "$remote_tip" ] && [ -n "$cached_tip" ] && [ "$remote_tip" != "$cached_tip" ]; then
        echo "worktree-claim: NOTE could not refresh '$branch'; the cached origin/$branch is STALE" >&2
        echo "worktree-claim:      (cached ${cached_tip%"${cached_tip#??????????}"} vs origin ${remote_tip%"${remote_tip#??????????}"}). Attaching to the cached tip —" >&2
        echo "worktree-claim:      re-fetch and reset before committing, or this resumes an old head." >&2
      fi
      # PIN the starting point to the immutable SHA we just verified, and create the worktree from
      # THAT rather than from the symbolic `origin/$branch`.
      #
      # Two defects close together here. Git resolves a symbolic starting point when `worktree add`
      # runs, not when the comparison above completed, so a sibling fetch landing in that gap moves
      # the ref and the worktree is silently created at a commit nothing verified. And `--track`
      # requires the starting point to be a ref git considers a trackable remote branch, which it is
      # not in a single-branch clone or any checkout whose `remote.origin.fetch` does not map this
      # branch — the explicit fetch above still creates the ref, but the add is refused with
      # `cannot set up tracking information` and no worktree exists.
      #
      # A SHA answers both: it cannot move, and it needs no tracking metadata to be a valid base.
      pinned_tip="$cached_tip"
      ;;
    2)
      # origin answered and does not have this branch — genuinely new work.
      git -C "$repo" worktree add -b "$branch" "$wt"
      return
      ;;
    *)
      # Could not ask. A stale tracking ref is still this branch's own lineage, so prefer it over a
      # fork and say plainly that its freshness is unverified.
      if git -C "$repo" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        base_freshness_unknown "origin/$branch (remote lookup failed)"
        # Pin here too. This arm attaches to the cached ref, so it carries the same re-resolution
        # race and the same `--track` refspec constraint as the arm above.
        pinned_tip="$(git -C "$repo" rev-parse --verify --quiet "refs/remotes/origin/$branch")" || pinned_tip=""
      else
        # Nothing to attach to and no way to ask. Creating the branch stays the behaviour here
        # BECAUSE remote state must never decide whether `add` succeeds — that is a pinned property
        # of this helper (four "advisory, not fatal" assertions), and failing would block ordinary
        # new-branch work during any network hiccup. Announce the ambiguity instead of hiding it: the
        # claim protocol independently compares the remote tip by SHA before pushing, so a fork is
        # caught there rather than silently kept.
        echo "worktree-claim: NOTE could not reach origin to check whether '$branch' already exists;" >&2
        echo "worktree-claim:      creating it locally — VERIFY the remote tip before pushing, because" >&2
        echo "worktree-claim:      an existing remote branch would be forked, not resumed." >&2
        git -C "$repo" worktree add -b "$branch" "$wt"
        return
      fi
      ;;
  esac

  # Both surviving arms resolved the tip to an immutable SHA. Fall back to the symbolic ref only if
  # neither could — that is the pre-existing behaviour, not a new path, and it stays reachable rather
  # than turning an unresolvable ref into a hard failure of `add`.
  if [ -n "$pinned_tip" ]; then
    # KEEP this status explicitly. `add_worktree_on` is called as `if ! add_worktree_on ...`, which
    # suppresses errexit for its entire body, so a refused creation does not abort here — and the
    # advisory `|| true` tracking call below would then supply the function's exit status, reporting
    # a worktree git refused as successfully claimed. Every other arm ends in `return` immediately
    # after its `worktree add`, so this is the one path where a later command can mask the failure.
    local add_rc=0
    git -C "$repo" worktree add -b "$branch" "$wt" "$pinned_tip" || add_rc=$?
    [ "$add_rc" -eq 0 ] || return "$add_rc"
    # Tracking is a convenience, restored separately and advisorily. `worktree add --track` couples it
    # to branch creation, so its refusal takes the whole add down with it; a separate call cannot.
    # `|| true` is what keeps that true — the worktree is already correctly created at the verified
    # SHA, and a missing upstream must never undo it.
    #
    # In an ordinary clone this writes exactly what `--track` wrote (`branch.<b>.remote=origin`,
    # `branch.<b>.merge=refs/heads/<b>`), so tracking behaviour is unchanged. In a narrow-refspec
    # clone it also refuses, for the same root reason the add did: git decides "is this a remote
    # branch" from `remote.origin.fetch`, not from the ref existing. That residual is deliberate and
    # bounded — the worktree is created on the right commit and simply carries no upstream, where
    # before it did not exist at all. The two config keys are NOT written by hand to force it: git
    # refuses because `git fetch` under that refspec would never update the ref, so the tracking it
    # declined to set up would be misleading rather than merely absent.
    git -C "$repo" branch --set-upstream-to="origin/$branch" "$branch" >/dev/null 2>&1 || true
  else
    git -C "$repo" worktree add --track -b "$branch" "$wt" "origin/$branch"
  fi
}

# physical_path prints PATH with symlinks resolved, even when its tail does not exist yet: it walks up
# to the nearest existing ancestor, resolves that, and re-applies the missing components one at a time.
# The tail is applied component by component, not appended, because it can carry `.` and `..`: a
# not-yet-created `new/../../x` climbs out of wherever the string appears to be, and containment
# judged on the uncollapsed string would admit exactly that escape. Missing components cannot be
# symlinks, so popping them lexically is exact.
physical_path() {
  local probe="$1" comp resolved
  local -a tail=()
  while [ ! -e "$probe" ] && [ "$probe" != "/" ]; do
    tail=("$(basename -- "$probe")" ${tail[@]+"${tail[@]}"})
    probe="$(dirname -- "$probe")"
  done
  resolved="$(cd "$probe" && pwd -P)"
  for comp in ${tail[@]+"${tail[@]}"}; do
    case "$comp" in
      . | '') ;;
      ..) resolved="$(dirname -- "$resolved")" ;;
      *) resolved="${resolved%/}/$comp" ;;
    esac
  done
  printf '%s\n' "$resolved"
}

# resolved_dir prints the physical path of directory <dir>, and fails when <dir> cannot be entered or the
# result is another directory: command substitution drops a trailing newline, so a path ending in one
# would otherwise come back as the path of a different directory.
resolved_dir() {
  local resolved
  resolved="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
  [ "$resolved" -ef "$1" ] || return 1
  printf '%s\n' "$resolved"
}

# refuse_other_directory exits 1 because <path>, given as the <kind> path, resolves to the physical path
# of a different directory, <resolved>, so every check would inspect that directory in its place.
refuse_other_directory() {
  echo "worktree-claim: the $1 path $(shquote "${2//$'\n'/\\n}") resolves to a different directory, $3." >&2
  echo "  A path ending in a newline loses it when it is resolved, so it cannot be checked; it is not claimed." >&2
  exit 1
}

# refuse_symlinked_submodule_path exits 1 when <path>, as given, passes through a symlink that sits where
# a superproject registers a submodule, or above such a path. git never checks a submodule out through a
# symlink, so the link's target holds no checkout of that submodule, and resolving <path> first would
# check the target as the standalone repository it looks like on its own.
refuse_symlinked_submodule_path() {
  local path="$1" rest comp prefix="" parent top rel name
  case "$path" in
    /*) ;;
    *) path="$PWD/$path" ;;
  esac
  rest="${path#/}"
  # Components are applied the way `cd` applies them: `..` removes the previous component, symlink or not.
  while [ -n "$rest" ]; do
    comp="${rest%%/*}"
    if [ "$comp" = "$rest" ]; then
      rest=""
    else
      rest="${rest#*/}"
    fi
    case "$comp" in
      '' | .) continue ;;
      ..)
        prefix="${prefix%/*}"
        continue
        ;;
    esac
    prefix="$prefix/$comp"
    [ -L "$prefix" ] || continue
    parent="$(resolved_dir "${prefix%/*}/")" || continue
    top="$(git -C "$parent" rev-parse --show-toplevel 2>/dev/null)" || continue
    top="$(resolved_dir "$top")" || continue
    rel="${parent%/}/$comp"
    rel="${rel#"$top"/}"
    [ "$rel" != "${parent%/}/$comp" ] || continue
    name="$(submodule_name_under "$top" "$rel")"
    [ -n "$name" ] || continue
    echo "worktree-claim: $1 passes through the symlink $prefix, at or above where $top registers submodule '$name'." >&2
    echo "  git never checks a submodule out through a symlink, so the link's target holds no checkout of that" >&2
    echo "  submodule, and it is not claimed. Remove the symlink, then populate the submodule from $(shquote "$top")" >&2
    echo "  with .claude/scripts/submodule-init.sh." >&2
    exit 1
  done
}

# refuse_uninitialized_repo stops `add` when <repo_path> is not the root of its own repository
# (monorepo#2755). An uninitialized submodule is an empty directory, and `git -C` on it resolves to the
# PARENT repository, so the helper used to report success while building a worktree of the wrong repo
# somewhere the run could not edit. Only a directory that is its own top level is a repo to work in.
refuse_uninitialized_repo() {
  local repo_abs="$1" top
  top="$(git -C "$repo_abs" rev-parse --show-toplevel 2>/dev/null)" || top=""
  [ -n "$top" ] && top="$(cd "$top" && pwd -P)"
  if [ "$top" != "$repo_abs" ]; then
    echo "worktree-claim: $repo_abs is not the root of its own repository (git resolves it to '${top:-nothing}')." >&2
    echo "  An uninitialized submodule looks exactly like this. Populate it first:" >&2
    echo "    .claude/scripts/submodule-init.sh <path>" >&2
    exit 1
  fi
}

# redact_url prints a URL for a diagnostic with any userinfo (`user:token@`) replaced by `***@`, and
# any query or fragment by `?***`, so a credential-bearing remote is never echoed. A config value can
# carry several URLs, separated by whitespace or control characters, and each is redacted; a separator
# other than a space is shown as an octal escape such as `\012`.
redact_url() {
  local value="$1" out="" segment sep code
  while :; do
    segment="${value%%[[:space:][:cntrl:]]*}"
    out="$out$(redact_url_segment "$segment")"
    value="${value:${#segment}}"
    [ -n "$value" ] || break
    sep="${value:0:1}"
    value="${value:1}"
    if [ "$sep" = " " ]; then
      out="$out "
    else
      printf -v code '%03o' "'$sep"
      out="$out\\$code"
    fi
  done
  printf '%s\n' "$out"
}

# redact_url_segment redacts one URL, and any URL embedded later in it, for redact_url.
redact_url_segment() {
  local url="$1" scheme="" authority rest
  case "$url" in
    *://*)
      scheme="${url%%://*}://"
      url="${url#*://}"
      ;;
  esac
  authority="${url%%/*}"
  rest="${url#"$authority"}"
  case "$authority" in
    *@*) authority="***@${authority##*@}" ;;
  esac
  case "$authority$rest" in
    *\?* | *\#*)
      rest="$authority$rest"
      authority=""
      rest="${rest%%[?#]*}?***"
      ;;
  esac
  case "$rest" in
    *://*) rest="${rest%%://*}$(redact_url_segment "://${rest#*://}")" ;;
  esac
  printf '%s%s%s\n' "$scheme" "$authority" "$rest"
}

# resolve_submodule_url prints the origin URL `git submodule sync` writes for the submodule at <path>
# whose .gitmodules URL is <url>. A relative URL (`./x`, `../x`) resolves against the superproject's
# remote: the remote the current branch names (an explicitly empty name names none), else origin; a
# remote with no URL falls back to the superproject's own path. Any other URL is printed unchanged.
# It prints nothing when git itself cannot resolve the URL, because more `..` components remain than it
# can drop, returns 3 when the remote's name or URL contains a newline, which git can carry into the
# result, and returns 4 when the remote's URL is set but empty, which git refuses to resolve against.
resolve_submodule_url() {
  local super="$1" url="$2" path="$3" branch remote configured base sep="/" relative=0 before result up rest
  case "$url" in
    ./* | ../*) ;;
    *)
      printf '%s\n' "$url"
      return 0
      ;;
  esac
  branch="$(git -C "$super" symbolic-ref --short -q HEAD 2>/dev/null)" || branch=""
  remote="origin"
  # Read NUL-delimited: command substitution would drop a trailing newline that git keeps. A remote
  # name with a newline names no configured remote, so it is refused rather than resolved.
  if [ -n "$branch" ] && IFS= read -r -d '' configured < <(git -C "$super" config -z --get "branch.$branch.remote" 2>/dev/null); then
    case "$configured" in
      *$'\n'*) return 3 ;;
    esac
    remote="$configured"
  fi
  # A URL that is set but empty is not an absent one: git aborts rather than resolve against it.
  base=""
  if IFS= read -r -d '' base < <(git -C "$super" config -z --get "remote.$remote.url" 2>/dev/null); then
    [ -n "$base" ] || return 4
  else
    base=""
  fi
  case "$base" in
    *$'\n'*) return 3 ;;
  esac
  [ -n "$base" ] || base="$super"
  base="${base%/}"
  # git reads a remote as a relative local path when it has no ':' before its first '/', and is
  # not absolute; it then resolves from `./<remote>`.
  before="${base%%:*}"
  if [ "${base#/}" = "$base" ] && { [ "$before" = "$base" ] || [ "${before#*/}" != "$before" ]; }; then
    relative=1
    case "$base" in
      ./* | ../*) ;;
      *) base="./$base" ;;
    esac
  fi
  while :; do
    case "$url" in
      ./*) url="${url#./}" ;;
      ../*)
        url="${url#../}"
        # As git does: drop the last component at the last '/', and only when none is left at the
        # last ':' (an scp-like host), after which the join uses ':'. A ':' inside a path is data.
        # With neither left, an absolute remote becomes `.`, and a relative one, or `.`, is an error.
        if [ "${base%/*}" != "$base" ]; then
          base="${base%/*}"
        elif [ "${base%:*}" != "$base" ]; then
          base="${base%:*}"
          sep=":"
        elif [ "$relative" -eq 1 ] || [ "$base" = "." ]; then
          return 0
        else
          base="."
        fi
        ;;
      *) break ;;
    esac
  done
  result="$base$sep$url"
  # Then, as `git submodule sync` writes it: without a trailing '/' or a leading `./`, and, when the
  # remote is a relative path, relative to the submodule's own directory instead of the superproject.
  case "$url" in
    */) result="${result%/}" ;;
  esac
  result="${result#./}"
  if [ "$relative" -eq 1 ]; then
    up="../"
    rest="$path"
    while [ "${rest#*/}" != "$rest" ]; do
      rest="${rest#*/}"
      up="../$up"
    done
    result="$up$result"
  fi
  printf '%s\n' "$result"
}

# registering_superproject finds which superproject registered the submodule whose shared git
# directory is <common> (`<parent-gitdir>/modules/<name>`), printing `<superproject>\n<name>`. A nested
# submodule lives under its immediate parent's git directory, so the innermost parent that registers
# the remaining name wins; a name may itself contain `/`, so an outer split is still tried after it.
registering_superproject() {
  local common="$1" rest="$1" parent name tree
  while :; do
    case "$rest" in
      */modules/*) ;;
      *) return 1 ;;
    esac
    parent="${rest%/modules/*}"
    name="${common#"$parent"/modules/}"
    case "$parent" in
      */.git) tree="${parent%/.git}" ;;
      *)
        # A linked worktree's admin directory names its working tree in `gitdir`; a submodule's git
        # directory names it in core.worktree.
        if [ -f "$parent/gitdir" ]; then
          tree="$(cat "$parent/gitdir" 2>/dev/null)" || tree=""
          tree="${tree%/.git}"
        else
          IFS= read -r -d '' tree < <(git config -z -f "$parent/config" --get core.worktree 2>/dev/null) || tree=""
        fi
        case "$tree" in
          '') ;;
          /*) ;;
          *) tree="$parent/$tree" ;;
        esac
        [ -z "$tree" ] || tree="$(resolved_dir "$tree")" || tree=""
        ;;
    esac
    if [ -n "$tree" ] && git config -f "$tree/.gitmodules" --get "submodule.$name.path" >/dev/null 2>&1; then
      printf '%s\n%s\n' "$tree" "$name"
      return 0
    fi
    rest="$parent"
  done
}

# submodule_name_at prints the name <super>/.gitmodules registers for path <rel>. When several
# sections claim one path, git uses the last, so this does too.
submodule_name_at() {
  local super="$1" rel="$2" record key name=""
  # NUL-delimited, key and value split by a newline: a submodule name may contain spaces.
  while IFS= read -r -d '' record; do
    [ "${record#*$'\n'}" = "$rel" ] || continue
    key="${record%%$'\n'*}"
    name="${key#submodule.}"
    name="${name%.path}"
  done < <(git config -f "$super/.gitmodules" -z --get-regexp '^submodule\..*\.path$' 2>/dev/null || true)
  printf '%s\n' "$name"
}

# refuse_unlocated_main exits 1 because the git directory <common> of linked worktree <repo> records no
# main checkout, so whether a superproject registers that checkout cannot be checked.
refuse_unlocated_main() {
  echo "worktree-claim: $1 is a linked worktree whose main checkout cannot be located from its git directory $2." >&2
  echo "  Whether a superproject registers that checkout cannot be checked, so it is not claimed." >&2
  echo "  Run this from the main checkout, or set core.worktree in $2/config to it." >&2
  exit 1
}

# superproject_owns succeeds when <super> is still a git working tree and, where the git directory of
# <repo> sits in a git directory's modules/, that git directory is <super>'s own. git, and a git
# directory's own path, can both name a superproject worktree that has since been deleted, and its
# path can hold anything now, so its .gitmodules says nothing about <repo> unless both hold.
superproject_owns() {
  local super="$1" repo="$2" common="$3" top super_git
  super="$(resolved_dir "$super")" || return 1
  top="$(git -C "$super" rev-parse --show-toplevel 2>/dev/null)" || return 1
  top="$(resolved_dir "$top")" || return 1
  [ "$top" = "$super" ] || return 1
  if [ -z "$common" ]; then
    common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
  fi
  common="$(resolved_dir "$common")" || return 1
  under_git_modules "$common" || return 0
  super_git="$(git -C "$super" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  super_git="$(resolved_dir "$super_git")" || return 1
  case "$common" in
    "$super_git"/modules/*) return 0 ;;
  esac
  return 1
}

# refuse_stale_superproject exits 1 because <super>, named as the superproject of <repo>, is not a
# git working tree whose git directory holds <repo>'s own.
refuse_stale_superproject() {
  echo "worktree-claim: $1 names $2 as its superproject, but $2 is no longer the git working tree that registered it." >&2
  echo "  Its .gitmodules cannot say what $1 should be, so it is not claimed. Run this from a checkout" >&2
  echo "  inside the live superproject, and remove a deleted worktree's leftover record with git worktree prune." >&2
  exit 1
}

# superproject_of prints the physical path of the superproject whose working tree holds <dir>, and
# nothing when there is none. It returns 2 when that path cannot be resolved to the same directory: git
# ends the path with a newline, and command substitution would drop one the path itself ends in too.
superproject_of() {
  local out
  out="$(git -C "$1" rev-parse --show-superproject-working-tree 2>/dev/null && printf x)" || return 0
  out="${out%x}"
  out="${out%$'\n'}"
  [ -n "$out" ] || return 0
  resolved_dir "$out" || return 2
}

# refuse_unresolvable_superproject exits 1 because the superproject around <dir> cannot be resolved.
refuse_unresolvable_superproject() {
  echo "worktree-claim: the superproject around $1 has a path that cannot be resolved to the same directory." >&2
  echo "  A path ending in a newline loses it when it is resolved, so its .gitmodules cannot be read; it is not claimed." >&2
  exit 1
}

# submodule_name_under prints the name of a submodule <super>/.gitmodules registers at <rel> or beneath
# it, and prints nothing when there is none.
submodule_name_under() {
  local super="$1" rel="$2" record path
  while IFS= read -r -d '' record; do
    path="${record#*$'\n'}"
    case "$path" in
      "$rel" | "$rel"/*) ;;
      *) continue ;;
    esac
    record="${record%%$'\n'*}"
    record="${record#submodule.}"
    printf '%s\n' "${record%.path}"
    return 0
  done < <(git config -f "$super/.gitmodules" -z --get-regexp '^submodule\..*\.path$' 2>/dev/null || true)
}

# registration_around prints the superproject around <dir>, <dir>'s path within it, and the submodule
# name that superproject registers at that path, one per line. It fails when no superproject registers it.
registration_around() {
  local dir top found
  dir="$(resolved_dir "$1")" || return 1
  top="$(git -C "${dir%/*}" rev-parse --show-toplevel 2>/dev/null)" || return 1
  top="$(resolved_dir "$top")" || return 1
  [ "${dir#"$top"/}" != "$dir" ] || return 1
  found="$(submodule_name_at "$top" "${dir#"$top"/}")"
  [ -n "$found" ] || return 1
  printf '%s\n%s\n%s' "$top" "${dir#"$top"/}" "$found"
}

# checkout_unproven succeeds when <dir> cannot be shown to be the checkout the index of the git directory
# <common> was written from: none of the first 50 files that index tracks outside a sparse checkout's
# exclusions is, under <dir>, the very file the index recorded (the same inode, with no second name), or
# the index cannot be read. The parent of a separate git directory that is merely named .git can hold a
# tracked file by chance, but a copy has an inode of its own, and a hard link to the checkout's file gives
# that inode a second name. An index that tracks nothing proves nothing, so it counts as unproven too.
checkout_unproven() {
  local dir="$1" common="$2" entry path listed=0 recorded actual links stat_line
  git --git-dir="$common" ls-files -z -t >/dev/null 2>&1 || return 0
  while IFS= read -r -d '' entry; do
    case "$entry" in
      "H "*) ;;
      *) continue ;;
    esac
    path="${entry#H }"
    listed=$((listed + 1))
    if [ -e "$dir/$path" ] || [ -L "$dir/$path" ]; then
      recorded="$(GIT_LITERAL_PATHSPECS=1 git --git-dir="$common" ls-files --debug -- "$path" 2>/dev/null |
        sed -n 's/.*[[:space:]]ino: \([0-9][0-9]*\).*/\1/p' | head -n 1)" || recorded=""
      # shellcheck disable=SC2012 # only the inode number and link count, the first and third fields, are read
      stat_line="$(ls -ldi -- "$dir/$path" 2>/dev/null | awk '{ print $1, $3; exit }')" || stat_line=""
      actual="${stat_line%% *}"
      links="${stat_line#* }"
      case "$recorded$actual$links" in
        '' | *[!0-9]*) ;;
        *)
          # The index keeps the low 32 bits of the inode number. A hard link shares the inode, so only a
          # file with no other name is the one the index recorded.
          if [ -n "$recorded" ] && [ -n "$actual" ] && [ "$recorded" -ne 0 ] && [ "$links" = 1 ] &&
            [ "$((actual % 4294967296))" -eq "$recorded" ]; then
            return 1
          fi
          ;;
      esac
    fi
    [ "$listed" -lt 50 ] || break
  done < <(git --git-dir="$common" ls-files -z -t 2>/dev/null)
  return 0
}

# under_git_modules succeeds when <common> sits in the `modules/` directory of a git directory, which is
# where git keeps a submodule's own git directory. A path that merely has a `modules` component does not.
under_git_modules() {
  local rest="$1" prefix
  while [ "${rest%/modules/*}" != "$rest" ]; do
    prefix="${rest%/modules/*}"
    if [ -n "$prefix" ] && git --git-dir="$prefix" rev-parse --git-dir >/dev/null 2>&1; then
      return 0
    fi
    rest="$prefix"
  done
  return 1
}

# origin_config_own <repo> <probe> <regexp> <url> succeeds when <repo> sees a setting matching <regexp>
# that the neutral <probe> does not: an entry from the repository's own config (other than an origin
# url or pushurl equal to the registered <url>), or shared entries that are not, in order, among the
# probe's. A setting only the probe sees, such as one a global includeIf "gitdir:/tmp/**" adds for its
# temporary path, never counts. A read that fails counts, so an error never looks like a clean result.
origin_config_own() {
  local repo="$1" probe="$2" re="$3" url="$4" scope origin entry i=0 rc=0
  local -a seen=()
  git -C "$probe" config --show-scope --show-origin -z --get-regexp "$re" >"$probe/.claim-probe-entries" 2>/dev/null || rc=$?
  [ "$rc" -le 1 ] || return 0
  git -C "$repo" config --show-scope --show-origin -z --get-regexp "$re" >"$probe/.claim-repo-entries" 2>/dev/null || rc=$?
  [ "$rc" -le 1 ] || return 0
  while IFS= read -r -d '' scope && IFS= read -r -d '' origin && IFS= read -r -d '' entry; do
    case "$scope" in
      local | worktree) ;;
      *) seen+=("$scope" "$origin" "$entry") ;;
    esac
  done <"$probe/.claim-probe-entries"
  while IFS= read -r -d '' scope && IFS= read -r -d '' origin && IFS= read -r -d '' entry; do
    case "$scope" in
      local | worktree)
        case "$entry" in
          "remote.origin.url"$'\n'"$url" | "remote.origin.pushurl"$'\n'"$url") continue ;;
        esac
        return 0
        ;;
    esac
    while [ "$i" -lt "${#seen[@]}" ] && { [ "${seen[i]}" != "$scope" ] || [ "${seen[i + 1]}" != "$origin" ] || [ "${seen[i + 2]}" != "$entry" ]; }; do
      i=$((i + 3))
    done
    [ "$i" -lt "${#seen[@]}" ] || return 0
    i=$((i + 3))
  done <"$probe/.claim-repo-entries"
  return 1
}

# probe_shares_scope succeeds when the throwaway repository <probe> sits where a gitdir-conditioned include
# written for <repo> could match it too: inside any git directory, or inside <repo>'s checkout, its
# superproject or its shared git directory.
probe_shares_scope() {
  local probe="$1" repo="$2" dir anchor
  dir="$(cd "$probe" 2>/dev/null && pwd -P)" || return 0
  case "$dir/" in
    */.git/*) return 0 ;;
  esac
  for anchor in \
    "$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" \
    "$(git -C "$repo" rev-parse --show-superproject-working-tree 2>/dev/null)" \
    "$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; do
    [ -n "$anchor" ] || continue
    anchor="$(cd "$anchor" 2>/dev/null && pwd -P)" || continue
    case "$dir/" in
      "$anchor"/*) return 0 ;;
    esac
  done
  return 1
}

# config_values prints what `git config -z <args>` reports for <repo>, hex-encoded. Command substitution
# drops trailing empty lines, so compared as plain text an empty value that overrides a shared one would
# read as absent.
config_values() {
  local repo="$1"
  shift
  { git -C "$repo" config -z "$@" 2>/dev/null || true; } | od -An -tx1 | tr -d ' \n'
}

# origin_redirects prints, one per line, what sends <repo>'s origin somewhere other than where <url>
# goes from a neutral repository: `URL rewrite` when the effective fetch or push URLs differ, and
# the name of any connection setting that differs: `core.sshCommand` or `core.gitProxy` (the command git
# runs to connect), or a curl proxy or pinned address, and `pack:remote.origin.<key>` for a pack command
# or remote helper of origin's own. The neutral repository is a throwaway one whose
# remote has origin's shape, so settings every repository shares give both the same answer, while one
# that applies only to <repo> (its own config, or a global file included only for it) shows up. One that
# applies only to the throwaway repository, such as an include keyed to its temporary path, does not.
# A rewrite keyed to the registered URL itself (a global insteadOf, or an include conditioned on
# hasconfig:remote.*.url) applies to every clone of that repository, like a mirror, so it is shared too.
# It prints `unverifiable` when the comparison cannot be made, and `checked` last once it has finished,
# so a caller never mistakes an aborted run for a clean one. The URL is written to the throwaway
# config file directly rather than passed on a command line, where other processes could read it, and
# the body runs in its own subshell so the throwaway repository is removed however the run ends.
origin_redirects() (
  local repo="$1" url="$2" esc urls pushurls i
  # probe is not local, so both traps still see it wherever the function is left; the subshell keeps it
  # from reaching the caller. A signal removes it directly rather than relying on the EXIT trap.
  probe=""
  trap '[ -z "$probe" ] || rm -rf "$probe"' EXIT
  trap '[ -z "$probe" ] || rm -rf "$probe"; exit 2' HUP INT TERM PIPE
  case "$url" in
    *$'\n'*)
      echo "unverifiable"
      return 0
      ;;
  esac
  probe="$(mktemp -d "${TMPDIR:-/tmp}/worktree-claim-probe.XXXXXX")" || {
    echo "unverifiable"
    return 0
  }
  # A probe inside the scope of an include written for <repo> would see what <repo> sees, so it is made
  # in /tmp instead, and the check is unverifiable when that is no better.
  if probe_shares_scope "$probe" "$repo"; then
    rm -rf "$probe"
    probe=""
    probe="$(mktemp -d /tmp/worktree-claim-probe.XXXXXX)" || probe=""
    if [ -z "$probe" ] || probe_shares_scope "$probe" "$repo"; then
      [ -z "$probe" ] || rm -rf "$probe"
      probe=""
      echo "unverifiable"
      return 0
    fi
  fi
  # An empty template keeps a user's init template, and any config it carries, out of the probe. HEAD
  # points outside refs/heads/, so no onbranch include applies to the probe: a branch of any name could
  # match a glob that also matches <repo>'s branch, and the redirect would then look shared.
  if ! git init -q --template= "$probe" >/dev/null 2>&1 ||
    ! git -C "$probe" symbolic-ref HEAD refs/worktree-claim-probe >/dev/null 2>&1; then
    rm -rf "$probe"
    probe=""
    echo "unverifiable"
    return 0
  fi
  esc="${url//\\/\\\\}"
  esc="${esc//\"/\\\"}"
  urls=0
  pushurls=0
  while IFS= read -r -d '' _; do urls=$((urls + 1)); done < <(git -C "$repo" config -z --get-all remote.origin.url 2>/dev/null || true)
  while IFS= read -r -d '' _; do pushurls=$((pushurls + 1)); done < <(git -C "$repo" config -z --get-all remote.origin.pushurl 2>/dev/null || true)
  {
    printf '[remote "probe"]\n'
    for ((i = 0; i < urls; i++)); do printf '\turl = "%s"\n' "$esc"; done
    for ((i = 0; i < pushurls; i++)); do printf '\tpushurl = "%s"\n' "$esc"; done
  } >>"$probe/.git/config"
  if { [ "$(git -C "$repo" remote get-url --all origin 2>&1)" != "$(git -C "$probe" remote get-url --all probe 2>&1)" ] ||
    [ "$(git -C "$repo" remote get-url --push --all origin 2>&1)" != "$(git -C "$probe" remote get-url --push --all probe 2>&1)" ]; } &&
    origin_config_own "$repo" "$probe" '^(url\..+\.(insteadof|pushinsteadof)|remote\.origin\.(url|pushurl))$' "$url"; then
    echo "URL rewrite"
  fi
  # git uses the last core.sshCommand, but tries every core.gitProxy in order.
  if { [ "$(config_values "$repo" --get core.sshCommand)" != "$(config_values "$probe" --get core.sshCommand)" ]; } &&
    origin_config_own "$repo" "$probe" '^core\.sshcommand$' "$url"; then
    echo "core.sshCommand"
  fi
  if { [ "$(config_values "$repo" --get-all core.gitProxy)" != "$(config_values "$probe" --get-all core.gitProxy)" ]; } &&
    origin_config_own "$repo" "$probe" '^core\.gitproxy$' "$url"; then
    echo "core.gitProxy"
  fi
  # For a curl remote, a proxy or a pinned address for its host decides which server answers. Every
  # http.*proxy and http.*curloptResolve entry is compared, URL-scoped ones included, not only the one
  # matching origin, so the URL stays off command lines.
  if { [ "$(config_values "$repo" --get-all remote.origin.proxy)" != "$(config_values "$probe" --get-all remote.origin.proxy)" ]; } &&
    origin_config_own "$repo" "$probe" '^remote\.origin\.proxy$' "$url"; then
    echo "remote.origin.proxy"
  fi
  if { [ "$(config_values "$repo" --get-regexp '^http\.(.+\.)?proxy$')" != "$(config_values "$probe" --get-regexp '^http\.(.+\.)?proxy$')" ]; } &&
    origin_config_own "$repo" "$probe" '^http\.(.+\.)?proxy$' "$url"; then
    echo "http.proxy"
  fi
  if { [ "$(config_values "$repo" --get-regexp '^http\.(.+\.)?curloptresolve$')" != "$(config_values "$probe" --get-regexp '^http\.(.+\.)?curloptresolve$')" ]; } &&
    origin_config_own "$repo" "$probe" '^http\.(.+\.)?curloptresolve$' "$url"; then
    echo "http.curloptResolve"
  fi
  # An extra header such as Host can make the same URL reach another repository on that server.
  if { [ "$(config_values "$repo" --get-regexp '^http\.(.+\.)?extraheader$')" != "$(config_values "$probe" --get-regexp '^http\.(.+\.)?extraheader$')" ]; } &&
    origin_config_own "$repo" "$probe" '^http\.(.+\.)?extraheader$' "$url"; then
    echo "http.extraHeader"
  fi
  # A custom pack command or remote helper is what fetch and push actually run, whatever the URL says.
  # One set for every repository in the global or system config reaches the same place from anywhere.
  local key
  for key in receivepack uploadpack vcs; do
    if { [ "$(config_values "$repo" --get-all "remote.origin.$key")" != "$(config_values "$probe" --get-all "remote.origin.$key")" ]; } &&
      origin_config_own "$repo" "$probe" "^remote\\.origin\\.$key\$" "$url"; then
      echo "pack:remote.origin.$key"
    fi
  done
  rm -rf "$probe"
  probe=""
  echo "checked"
)

# refuse_foreign_submodule_origin_checked stops `add` or `acquire` when <repo_path> is a populated
# submodule whose `origin` is not the repository its superproject's .gitmodules names (monorepo#3010).
# Such a checkout is its own top level, so refuse_uninitialized_repo admits it, and every commit made
# there would target the wrong repository while every message names the submodule.
#
# origin must be exactly what `git submodule sync` writes: the registered URL, resolved as git
# resolves a relative one, byte for byte. Two spellings git might treat as one repository are not
# accepted as equal, because whether they are depends on the server; `submodule sync` restores the
# exact URL. Nothing that applies only to this repository may send origin elsewhere either: a
# pushurl, a URL rewrite, core.sshCommand, core.gitProxy, a curl proxy, http.curloptResolve or
# http.extraHeader in its own config or in a global file included only for it, or a custom receive-pack,
# upload-pack or remote helper. A plain push from the checked-out branch must go to origin as well.
# Settings that apply to every repository, the superproject included, are not this check's concern. A
# repository that is not a submodule is not checked: nothing names what it should be.
#
# `add` passes, as <verified>, the checkout it has already checked and created the new worktree from.
refuse_foreign_submodule_origin_checked() {
  local repo_abs="$1" verified="${2:-}" super rel name="" common="" worktree="" main="" found admin raw="" expected="" resolved=0 shown_expected url configured="" redirects="" matched=0 foreign=0 packs="" key setting checked
  local inplace head_branch push_remote="" pushto="" gitdir common_phys verified_common selector main_common
  local -a selectors
  super="$(superproject_of "$repo_abs")" || refuse_unresolvable_superproject "$repo_abs"
  if [ -n "$super" ]; then
    rel="${repo_abs#"$super"/}"
    name="$(submodule_name_at "$super" "$rel")"
  else
    # A linked worktree of a submodule can sit outside its superproject, where git reports none. Its
    # shared git directory records the submodule's main checkout in core.worktree, and that checkout
    # sits in the superproject wherever the superproject keeps its own git directory.
    common="$(git -C "$repo_abs" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common=""
    # With extensions.worktreeConfig the setting can live in config.worktree. Both files are read
    # directly, because git itself refuses to run once core.worktree names a missing directory.
    # Read NUL-delimited: command substitution would drop a trailing newline and name another checkout.
    if [ -n "$common" ]; then
      IFS= read -r -d '' worktree < <(git config -z -f "$common/config" --get core.worktree 2>/dev/null) || worktree=""
      if [ -z "$worktree" ] && [ "$(git config -f "$common/config" --type=bool --get extensions.worktreeConfig 2>/dev/null)" = "true" ]; then
        IFS= read -r -d '' worktree < <(git config -z -f "$common/config.worktree" --get core.worktree 2>/dev/null) || worktree=""
      fi
    fi
    main="$worktree"
    # A submodule cloned in place keeps its git directory at <checkout>/.git and sets no core.worktree,
    # so its main checkout is that directory's parent. A separate git directory that is merely named
    # .git keeps its checkout elsewhere, recorded nowhere, so the parent counts only when it holds the
    # files the index was written from.
    if [ -z "$main" ]; then
      case "$common" in
        */.git) main="${common%/.git}" ;;
      esac
      if [ -n "$main" ] && checkout_unproven "$main" "$common"; then
        main=""
      fi
    fi
    # A git directory kept apart from its checkout records no main checkout, but a worktree `add` has
    # just created from a checked checkout of the same repository sits wherever that checkout does. Its
    # own config is still compared below.
    if [ -z "$main" ] && [ -n "$verified" ] && [ -n "$common" ]; then
      verified_common="$(git -C "$verified" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || verified_common=""
      [ -z "$verified_common" ] || verified_common="$(cd "$verified_common" 2>/dev/null && pwd -P)" || verified_common=""
      common_phys="$(cd "$common" 2>/dev/null && pwd -P)" || common_phys=""
      if [ -n "$verified_common" ] && [ "$verified_common" = "$common_phys" ]; then
        main="$verified"
      fi
    fi
    case "$main" in
      '' | /*) ;;
      *) main="$common/$main" ;;
    esac
    [ -z "$main" ] || main="$(resolved_dir "$main")" || main=""
    # core.worktree can name any directory. It names this repository's primary checkout only when that
    # checkout's own git directory is this one. Every linked checkout shares this directory as its common
    # directory, so that is not compared; otherwise the real checkout is unlocated, wherever it sits.
    if [ -n "$main" ] && [ -n "$worktree" ]; then
      main_common="$(git -C "$main" rev-parse --absolute-git-dir 2>/dev/null)" || main_common=""
      [ -z "$main_common" ] || main_common="$(resolved_dir "$main_common")" || main_common=""
      common_phys="$(resolved_dir "$common")" || common_phys=""
      if [ -z "$main_common" ] || [ "$main_common" != "$common_phys" ]; then
        main=""
      fi
    fi
    if [ -n "$main" ]; then
      super="$(superproject_of "$main")" || refuse_unresolvable_superproject "$main"
    fi
    if [ -n "$super" ]; then
      rel="${main#"$super"/}"
      name="$(submodule_name_at "$super" "$rel")"
    fi
    # An in-place clone's checkout is where its git directory sits, whatever core.worktree names now,
    # so the superproject around that directory decides whether it is a registered submodule. A bare
    # repository has no checkout, but its git directory can itself sit at a registered path.
    if [ -z "$name" ] && [ -n "$common" ]; then
      inplace=""
      case "$common" in
        */.git) inplace="${common%/.git}" ;;
        *)
          if [ "$(git config -f "$common/config" --type=bool --get core.bare 2>/dev/null)" = "true" ]; then
            inplace="$common"
          fi
          ;;
      esac
      if [ -n "$inplace" ] && found="$(registration_around "$inplace")"; then
        super="${found%%$'\n'*}"
        found="${found#*$'\n'}"
        rel="${found%%$'\n'*}"
        name="${found#*$'\n'}"
      fi
    fi
  fi
  if [ -z "$super" ]; then
    # Without a main checkout, the shared git directory's own path still records which superproject
    # registered it, and under which name.
    case "$common" in
      */.git/modules/* | */.git/worktrees/*/modules/*)
        # A submodule's git directory records its checkout in core.worktree. One that records none is a
        # separate git directory that merely sits under modules/, so its path proves no registration.
        [ -n "$worktree" ] || refuse_unlocated_main "$repo_abs" "$common"
        ;;
      *)
        # A standalone repository may keep its git directory elsewhere and point core.worktree back at
        # its checkout; nothing registers it, so there is nothing to check. A git directory under another
        # git directory's `modules/` is a submodule's, wherever core.worktree points, and a core.worktree
        # that names a checkout which no longer exists may be one too, so neither is waved through.
        if [ -z "$worktree" ]; then
          # Without core.worktree, a git directory kept outside its checkout (--separate-git-dir)
          # records no main checkout at all, so a linked worktree cannot show whether that checkout sits
          # at a registered submodule path. The main checkout itself is where git just looked, and a
          # bare repository has none.
          [ -z "$main" ] || return 0
          gitdir="$(git -C "$repo_abs" rev-parse --absolute-git-dir 2>/dev/null)" || gitdir=""
          [ -z "$gitdir" ] || gitdir="$(cd "$gitdir" 2>/dev/null && pwd -P)" || gitdir=""
          common_phys="$(cd "$common" 2>/dev/null && pwd -P)" || common_phys=""
          if [ -n "$gitdir" ] && [ "$gitdir" = "$common_phys" ]; then
            return 0
          fi
          [ "$(git config -f "$common/config" --type=bool --get core.bare 2>/dev/null)" != "true" ] || return 0
          refuse_unlocated_main "$repo_abs" "$common"
        fi
        # A .git file can point any directory at this git directory, so the checkout core.worktree
        # names proves nothing when looked for from a linked worktree. It is trusted only from the
        # primary checkout itself, where git resolves to this directory, or for a worktree `add` has
        # just created from a checkout it checked.
        if ! under_git_modules "$common" && [ -n "$main" ]; then
          gitdir="$(git -C "$repo_abs" rev-parse --absolute-git-dir 2>/dev/null)" || gitdir=""
          [ -z "$gitdir" ] || gitdir="$(resolved_dir "$gitdir")" || gitdir=""
          common_phys="$(resolved_dir "$common")" || common_phys=""
          if [ -n "$gitdir" ] && [ "$gitdir" = "$common_phys" ]; then
            return 0
          fi
          if [ -n "$verified" ] && [ "$main" = "$(resolved_dir "$verified" || true)" ]; then
            return 0
          fi
        fi
        echo "worktree-claim: $repo_abs shares a git directory with a separate checkout, but no superproject registers it." >&2
        echo "  Its origin cannot be checked against a .gitmodules entry, so it is not claimed." >&2
        echo "  If it is a submodule, run this from a checkout inside its superproject instead;" >&2
        echo "  otherwise run this from the repository's own checkout." >&2
        exit 1
        ;;
    esac
    if found="$(registering_superproject "$common")"; then
      super="${found%%$'\n'*}"
      name="${found#*$'\n'}"
    else
      case "$common" in
        */.git/worktrees/*/modules/*)
          # A submodule of a linked superproject worktree: <top>/.git/worktrees/<id>/modules/<name>.
          super="${common%%/.git/worktrees/*}"
          admin="${common#"$super"/.git/worktrees/}"
          name="${admin#*/modules/}"
          admin="$super/.git/worktrees/${admin%%/*}"
          super="$(cat "$admin/gitdir" 2>/dev/null)" || super=""
          super="${super%/.git}"
          ;;
        *)
          super="${common%%/.git/modules/*}"
          name="${common#*/.git/modules/}"
          ;;
      esac
    fi
    IFS= read -r -d '' rel < <(git config -z -f "$super/.gitmodules" --get "submodule.$name.path" 2>/dev/null) || rel="$name"
  fi
  if [ -n "$super" ] && ! superproject_owns "$super" "$repo_abs" "$common"; then
    refuse_stale_superproject "$repo_abs" "$super"
  fi
  # Read NUL-delimited: command substitution would drop a trailing newline that `submodule sync` keeps.
  if [ -n "$name" ]; then
    IFS= read -r -d '' raw < <(git config -z -f "$super/.gitmodules" --get "submodule.$name.url" 2>/dev/null) || raw=""
  fi
  case "$raw" in
    '' | *$'\n'*) ;;
    *) expected="$(resolve_submodule_url "$super" "$raw" "$rel")" || resolved=$? ;;
  esac
  # Every configured url and pushurl of origin must be the registered URL itself. Values are read
  # NUL-delimited, because a value can contain a newline.
  while IFS= read -r -d '' url; do
    [ -n "$url" ] || continue
    configured="$configured${configured:+, }$(redact_url "$url")"
    if [ -n "$expected" ] && [ "$url" = "$expected" ]; then
      matched=$((matched + 1))
    else
      foreign=1
    fi
  done < <(git -C "$repo_abs" config -z --get-all remote.origin.url 2>/dev/null
    git -C "$repo_abs" config -z --get-all remote.origin.pushurl 2>/dev/null || true)
  # A setting that applies only to this repository can still send fetch and push elsewhere.
  # A comparison that did not finish is not a clean one.
  if [ "$matched" -gt 0 ] && [ "$foreign" -eq 0 ]; then
    checked=0
    while IFS= read -r setting; do
      case "$setting" in
        '') ;;
        checked) checked=1 ;;
        pack:*)
          packs="$packs${packs:+, }${setting#pack:}"
          foreign=1
          ;;
        *)
          redirects="$redirects${redirects:+, }$setting"
          foreign=1
          ;;
      esac
    done < <(origin_redirects "$repo_abs" "$expected")
    if [ "$checked" -eq 0 ]; then
      redirects="$redirects${redirects:+, }unverifiable"
      foreign=1
    fi
  fi
  # A plain push goes to the branch's push remote, which only defaults to origin. "." names this
  # repository itself, so a push there never reaches origin either. A selector set to an empty value is
  # not an unset one: some git versions pick the empty remote and the push fails, so it is refused too.
  # Selectors are read NUL-delimited: git keeps a trailing newline that command substitution would drop.
  head_branch="$(git -C "$repo_abs" symbolic-ref -q --short HEAD 2>/dev/null)" || head_branch=""
  selectors=()
  [ -z "$head_branch" ] || selectors+=("branch.$head_branch.pushRemote")
  selectors+=(remote.pushDefault)
  [ -z "$head_branch" ] || selectors+=("branch.$head_branch.remote")
  for selector in "${selectors[@]}"; do
    IFS= read -r -d '' push_remote < <(git -C "$repo_abs" config -z --get "$selector" 2>/dev/null) || continue
    case "$push_remote" in
      origin) ;;
      '')
        pushto="<empty, from $selector>"
        foreign=1
        ;;
      *)
        pushto="$(redact_url "${push_remote//$'\n'/\\n}")"
        foreign=1
        ;;
    esac
    break
  done
  if [ "$foreign" -eq 1 ] || [ "$matched" -eq 0 ]; then
    shown_expected="<not registered at $rel>"
    if [ -n "$expected" ]; then
      shown_expected="$(redact_url "$expected")"
    elif [[ $raw == *$'\n'* ]]; then
      shown_expected="<$(redact_url "${raw//$'\n'/\\n}") contains a newline, so origin cannot be verified against it>"
    elif [ "$resolved" -eq 3 ]; then
      shown_expected="<$(redact_url "$raw") is relative to a superproject remote whose name or URL contains a newline, so origin cannot be verified against it>"
    elif [ "$resolved" -eq 4 ]; then
      shown_expected="<$(redact_url "$raw") is relative to a superproject remote URL that is set but empty, so git cannot resolve it>"
    elif [ -n "$raw" ]; then
      shown_expected="<$(redact_url "$raw") climbs past the root of the superproject's remote, so git cannot resolve it>"
    fi
    echo "worktree-claim: $repo_abs is a submodule of $super whose origin is not the repository .gitmodules names." >&2
    echo "  .gitmodules url: ${shown_expected}" >&2
    echo "  origin urls:     ${configured:-<none>}" >&2
    echo "  (origin must be exactly the registered URL, as \`git submodule sync\` writes it.)" >&2
    [ -z "$redirects" ] || echo "  redirected by:   ${redirects} (config that applies only to this repository)" >&2
    [ -z "$packs" ] || echo "  custom transport: ${packs} (it decides what fetch and push reach, whatever the url)" >&2
    [ -z "$pushto" ] || echo "  push remote:      ${pushto} (a plain git push from ${head_branch:-HEAD} goes there, not to origin)" >&2
    echo "  Work committed here would land in the wrong repository. Point origin at the registered URL:" >&2
    echo "    git -C $(shquote "$super") submodule sync -- $(shquote "$rel")" >&2
    echo "  and remove any remote.origin.pushurl, receivepack, uploadpack or vcs, and any url.<base>.insteadOf," >&2
    echo "  url.<base>.pushInsteadOf, core.sshCommand, core.gitProxy, remote.origin.proxy, http.proxy," >&2
    echo "  http.curloptResolve or http.extraHeader that applies only to this repository, including through" >&2
    echo "  an includeIf in a global config. A remote.pushDefault, branch.<name>.pushRemote or" >&2
    echo "  branch.<name>.remote must name origin." >&2
    exit 1
  fi
}

# refuse_foreign_submodule_origin runs the check with xtrace off: remote URLs can carry credentials,
# and `bash -x` would print them before they are redacted.
refuse_foreign_submodule_origin() {
  if [[ $- == *x* ]]; then
    set +x
    refuse_foreign_submodule_origin_checked "$@"
    set -x
  else
    refuse_foreign_submodule_origin_checked "$@"
  fi
}

# refuse_unwritable_location stops `add` from building a worktree the caller cannot edit (monorepo#2755).
# A harness session runs inside <checkout>/.claude/worktrees/<slug>, and its write guard refuses every
# Edit/Write into <checkout> outside that directory — including a sibling <checkout>/.claude/worktrees/
# maint-* tree. Placing a per-run worktree there succeeded here and failed only on the first edit, one
# or more calls later. This mirrors the guard's rule exactly, so it refuses nothing the guard admits:
# callers outside a session worktree, and targets outside the session's checkout, are unaffected.
refuse_unwritable_location() {
  local wt_phys cwd shared_root rest slug session_root
  wt_phys="$(physical_path "$1")"
  cwd="$(pwd -P)"
  case "$cwd" in
    */.claude/worktrees/*) ;;
    *) return 0 ;;
  esac
  shared_root="${cwd%%/.claude/worktrees/*}"
  rest="${cwd#"$shared_root"/.claude/worktrees/}"
  slug="${rest%%/*}"
  session_root="$shared_root/.claude/worktrees/$slug"
  case "$wt_phys" in
    "$session_root" | "$session_root"/*) return 0 ;;
    "$shared_root"/*) ;;
    *) return 0 ;;
  esac
  echo "worktree-claim: $wt_phys is outside this session's worktree $session_root." >&2
  echo "  The session write guard refuses edits there, so the new worktree could never be changed." >&2
  echo "  Place per-run worktrees under the session worktree instead, e.g.:" >&2
  echo "    $session_root/.claude/worktrees/$(basename -- "$wt_phys")" >&2
  echo "  and pass the session worktree's own submodule (after submodule-init.sh) as <repo_path>." >&2
  exit 1
}

cmd_add() {
  local repo="$1" wt="$2" branch="$3" owner="$4"
  [ -d "$repo" ] || fail "repo path is not a directory: $repo"
  [ -n "$wt" ] && [ -n "$branch" ] && [ -n "$owner" ] || usage
  local repo_abs
  refuse_symlinked_submodule_path "$repo"
  repo_abs="$(cd "$repo" && pwd -P)" || fail "cannot resolve repo path: $repo"
  [ "$repo_abs" -ef "$repo" ] || refuse_other_directory repo "$repo" "$repo_abs"
  case "$wt" in
    /*) ;;
    *) wt="$repo_abs/$wt" ;;
  esac
  # Refused before anything is created: a path whose newline is dropped on resolution could not be
  # resolved again to take the new worktree back.
  case "$wt" in
    *$'\n'*)
      echo "worktree-claim: the new worktree path $(shquote "${wt//$'\n'/\\n}") contains a newline; it is not created." >&2
      exit 1
      ;;
  esac
  if [ -e "$wt" ]; then
    fail "worktree path already exists: $wt"
  fi
  refuse_uninitialized_repo "$repo_abs"
  refuse_foreign_submodule_origin "$repo_abs"
  refuse_unwritable_location "$wt"
  # Create parent so git worktree add can place the tree.
  mkdir -p "$(dirname "$wt")"
  # Hold the shared lock across the WHOLE creation, not around each `git worktree add`.
  # add_worktree_on has several branch-shape paths, and the ones that create a ref do it in more
  # than one step (resolve a pinned tip, then add), so a per-command lock would still leave a gap
  # between them. branch_op_lock_run runs its command in a SUBSHELL, which is safe here because
  # add_worktree_on needs no caller-visible shell state — it works through its own locals, the
  # repository's on-disk worktree state, diagnostics on stderr, and its exit status. Wrapping the
  # whole function means every internal add inherits the one lock.
  local note
  note="$(mktemp "${TMPDIR:-/tmp}/worktree-claim-branch.XXXXXX")" || fail "cannot create a temporary file"
  # The resolved path, not <repo> as given: a hook can repoint a symlinked <repo> during creation, and
  # rollback must still act on the repository the worktree was created in.
  PENDING_REPO="$repo_abs"
  PENDING_BRANCH="$branch"
  PENDING_WT="$wt"
  PENDING_OWNER="$owner"
  PENDING_NOTE="$note"
  if ! branch_op_lock_run "$repo_abs" \
    --timeout-sec "${BRANCH_OP_LOCK_TIMEOUT_SEC:-120}" \
    -- add_worktree_noting_new_branch "$repo_abs" "$wt" "$branch" "$note"; then
    fail "git worktree add failed for $wt (branch $branch)"
  fi
  # Config can apply to the new worktree alone, through an includeIf onbranch: for its branch or a
  # gitdir: pattern that matches its own git directory, so the check on <repo> above could not see it.
  local wt_phys
  wt_phys="$(cd "$wt" && pwd -P)" || fail "cannot resolve the new worktree path: $wt"
  [ "$wt_phys" -ef "$wt" ] || refuse_other_directory "new worktree" "$wt" "$wt_phys"
  refuse_foreign_submodule_origin "$wt_phys" "$repo_abs"
  # Claim BEFORE the advisory freshness check, not after. That check makes up to two bounded remote
  # calls, so it can hold the newly-created tree unclaimed for the length of both timeouts — a window
  # in which a concurrent run can take the marker, leaving this invocation to create the worktree and
  # branch and then exit 3 without the lane it just built. Ownership is the point of `add`; freshness
  # is a NOTE, so the note waits.
  cmd_acquire "$wt" "$owner" fresh
  # Rollback stays armed until add owns the worktree, so a failed claim takes it back too.
  rm -f "$note"
  PENDING_NOTE=""
  # `|| true`: the check is advisory by contract, so its status must never decide whether `add`
  # succeeded. Every path in it returns 0 today, but relying on that couples the claim's exit code to
  # the internals of a NOTE -- one future `return 1` on an unresolvable comparison would abort the
  # claim under `set -e`, after the worktree and branch were already created.
  warn_if_base_is_stale "$repo_abs" "$wt" || true
  echo "worktree-claim: added $wt on $branch owner=$owner"
}

# base_freshness_unknown reports that the comparison could not be made. Both unresolvable paths emit
# it: staying silent would be indistinguishable from "base is current", which is the exact confusion
# the staleness check below exists to remove.
base_freshness_unknown() {
  echo "worktree-claim: NOTE could not resolve $1 — base freshness UNKNOWN, verify before" >&2
  echo "worktree-claim:      concluding anything about current upstream behaviour." >&2
}

# How long an advisory remote call may take before it is abandoned. Short on purpose: this runs on
# the creation path of every worktree, and its answer is a NOTE, never a gate.
WORKTREE_CLAIM_REMOTE_TIMEOUT_DEFAULT=10
WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS="${WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS:-$WORKTREE_CLAIM_REMOTE_TIMEOUT_DEFAULT}"

# The bound is handed straight to `sleep`, so a malformed value makes that `sleep` fail instantly and
# collapses the bound to roughly zero: the remote is abandoned before it can answer, and a REACHABLE
# remote is then reported UNKNOWN for a reason nothing states.
#
# The accept condition is "all digits AND at least one non-zero digit", which is deliberately not the
# same as "not equal to 0". Zero is a well-formed integer that is not a bound, and it has infinitely
# many spellings: `00` and `000` are digit-only, are not the literal `0`, and `sleep` returns from all
# of them immediately. Matching a VALUE rather than a set of spellings is what makes this closed --
# an earlier round rejected only `0` and let `00` through. `0001` is accepted, and correctly so: it
# is an unusual spelling of a genuine 1-second bound.
#
# Validated HERE, once, rather than inside bounded_remote: both call sites redirect that function's
# stderr (`2>/dev/null`, so an advisory remote failure cannot abort the claim), which would swallow
# the notice at exactly the moment it matters. Reporting the rejection is the point -- falling back
# silently would trade one invisible failure for another.
# The RANGE matters as much as the spelling, and both ends defeat the bound. `sleep` is what enforces
# it, and BSD sleep (the primary host) rejects a value at/above ~2^31 outright -- usage error, returns
# instantly -- so the killer fires immediately and TERMs a perfectly reachable remote: the bound
# collapses to ~0 and every claim reports UNKNOWN. GNU sleep accepts the same value and waits ~317
# years, i.e. no bound at all. A merely large in-range value (`600000`, the "someone meant
# milliseconds" case) is unbounded on both. So accept only 1..3600.
#
# LENGTH is checked BEFORE the numeric comparison, and that ordering is load-bearing: `[` parses its
# operands as machine integers, so `[ 99999999999999999999 -ge 1 ]` does not return false -- it errors
# ("integer expression expected") with status 2, which inside an `if` is indistinguishable from a
# clean false and would fail OPEN. Digits-only is established first, so the length test is safe.
case "$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS" in
  *[!0-9]* | '') worktree_claim_timeout_usable=no ;;
  *[1-9]*)
    if [ "${#WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS}" -le 4 ] &&
      [ "$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS" -ge 1 ] &&
      [ "$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS" -le 3600 ]; then
      worktree_claim_timeout_usable=yes
    else
      worktree_claim_timeout_usable=no
    fi
    ;;
  *) worktree_claim_timeout_usable=no ;;
esac
if [ "$worktree_claim_timeout_usable" = no ]; then
  echo "worktree-claim: NOTE ignoring unusable WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS=" \
    "'$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS', using ${WORKTREE_CLAIM_REMOTE_TIMEOUT_DEFAULT}s" >&2
  WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS="$WORKTREE_CLAIM_REMOTE_TIMEOUT_DEFAULT"
fi
unset worktree_claim_timeout_usable

# bounded_remote runs an advisory remote git call that can never hang the claim.
#
# Both remote calls below happen inside cmd_add, where the freshness check is explicitly allowed to
# fail — so a remote that never answers must not block worktree creation. Two different hangs are
# possible and they need different fixes: a credential or passphrase PROMPT waits forever (closed by
# GIT_TERMINAL_PROMPT and ssh BatchMode), and an UNREACHABLE host waits on TCP (closed by the timer).
#
# Deliberately not coreutils `timeout`: it is absent from a stock macOS, which is both this script's
# primary host and one leg of the CI matrix, so a timeout-based bound would silently not apply on the
# platform that needs it most. The killer subshell below is portable to bash 3.2.
#
# Two non-obvious details, both verified rather than assumed:
#   * the command is `wait`ed on, not polled with `kill -0` — a finished child stays a zombie until it
#     is reaped, so a poll loop would spin until the deadline instead of returning immediately;
#   * the killer's stdout is redirected, because it would otherwise inherit and hold open a caller's
#     pipe, making every call take the full timeout even when git answered instantly.
#
# plugin-definition-currency.sh carried the same function, statement for statement (monorepo#3824),
# until it became a Go program (monorepo#2851) whose bound follows the same rules. A fix made there
# once never reached here: this copy replaced the ssh command a repository configures with plain
# `ssh`, and set no connect timeout.
bounded_remote() {
  local secs="$1"
  shift
  local cmd_pid killer_pid rc=0 had_monitor=0
  # GIT_SSH_COMMAND outranks core.sshCommand and GIT_SSH, so setting it to plain `ssh` would
  # replace a transport the repository configured (a deploy key, a jump host). Start from
  # whichever of the three git itself would have used. Every caller bounds
  # `git -C <repository> ...`, which is how that repository's own setting is found.
  local base_ssh="${GIT_SSH_COMMAND:-}" repo="" variant="${GIT_SSH_VARIANT:-}" program
  if [ "${1-}" = git ] && [ "${2-}" = -C ]; then repo="${3-}"; fi
  if [ -z "$base_ssh" ] && [ -n "$repo" ]; then
    base_ssh="$(git -C "$repo" config --get core.sshCommand 2>/dev/null || true)"
  fi
  [ -n "$base_ssh" ] || base_ssh="${GIT_SSH:-ssh}"
  # The two options added below are OpenSSH's. git also runs plink, putty and wrappers that take
  # neither (ssh.variant), and such a transport fails every call it is handed them on: a failed
  # `ls-remote` here reads a remote-only branch as unknown. So they go only to a command git
  # itself treats as OpenSSH: one declared so, or, undeclared, one named `ssh`. Any other runs
  # exactly as configured, and the watchdog below is what bounds it.
  if [ -z "$variant" ] && [ -n "$repo" ]; then
    variant="$(git -C "$repo" config --get ssh.variant 2>/dev/null || true)"
  fi
  if [ -z "$variant" ] || [ "$variant" = auto ]; then
    program="${base_ssh%% *}"
    case "${program##*/}" in
      ssh) variant=ssh ;;
      *) variant=other ;;
    esac
  fi
  # Job control gives the background command its OWN process group, which is what makes the whole
  # transport tree killable. git delegates to a helper (`git remote-ext`, ssh, git-remote-https); a
  # kill aimed at the git pid alone leaves that helper reparented and running to ITS native timeout,
  # and `add` can time out twice per call, so an unresponsive remote accumulates them.
  case "$-" in *m*) had_monitor=1 ;; esac
  set -m
  if [ "$variant" = ssh ]; then
    GIT_TERMINAL_PROMPT=0 \
      GIT_SSH_COMMAND="$base_ssh -o BatchMode=yes -o ConnectTimeout=$secs" "$@" &
  else
    GIT_TERMINAL_PROMPT=0 "$@" &
  fi
  cmd_pid=$!
  # The killer is started while job control is STILL on, so it too gets its own process group. That
  # is what makes it killable as a tree: the subshell's `sleep` is a separate child, and a signal to
  # the subshell's pid alone does not reach it -- so on the fast path, where the command answers long
  # before the deadline, the timer's `sleep` outlived the call and ran to its full duration. Every
  # normal `add` leaked one or two of them.
  (
    sleep "$secs"
    # Negative pid = the process GROUP. Falls back to the single pid if the group is already gone
    # (or job control was unavailable), so a host without it degrades to the previous behaviour
    # rather than failing to time out at all.
    kill -TERM -"$cmd_pid" 2>/dev/null || kill -TERM "$cmd_pid" 2>/dev/null
  ) >/dev/null 2>&1 &
  killer_pid=$!
  [ "$had_monitor" -eq 1 ] || set +m
  # `wait` reports a signal-killed job on the SHELL's stderr, so it is silenced here rather than at
  # each call site.
  { wait "$cmd_pid" || rc=$?; } 2>/dev/null
  # Group first, so the timer's own `sleep` child goes with it; single pid only as the fallback for
  # a host where job control was unavailable and no separate group exists.
  kill -TERM -"$killer_pid" 2>/dev/null || kill -TERM "$killer_pid" 2>/dev/null || true
  { wait "$killer_pid" || true; } 2>/dev/null
  # SIGTERM is catchable AND ignorable, so the timer's TERM only *asks* the tree to stop. `wait`
  # above returns as soon as GIT exits -- git honours TERM -- but a transport helper that ignores it
  # survives, reparented, running to its own native timeout. `add` then reports success while
  # leaving a process behind, and it can do so twice per call.
  #
  # The sweep has to be HERE rather than as a second stage inside the killer: `wait` returns the
  # moment git dies and the very next line kills the killer, so anything scheduled after a grace
  # period in that subshell is cancelled before it ever runs. (Verified -- a grace-then-KILL written
  # inside the killer left the orphan alive, and the test failed identically with and without it.)
  #
  # SIGKILL cannot be trapped, so this is what actually reaps the group. No grace period is owed:
  # `wait` has already returned, so the command is finished and every remaining group member is by
  # definition a descendant that outlived it. Sleeping first would also charge the delay to EVERY
  # call, including the fast success path, to no purpose. On that path the group is already empty
  # and the kill is a silent no-op.
  kill -KILL -"$cmd_pid" 2>/dev/null || true
  return "$rc"
}

# shquote renders "$1" as one single-quoted shell word, so a path or ref containing spaces, newlines,
# or shell metacharacters prints as a single safely reusable argument rather than something that
# would re-split or be interpreted if pasted back into a shell.
#
# The escaping is a parameter expansion rather than `$(… | sed …)`: command substitution strips
# TRAILING NEWLINES, so a path ending in one was quoted as a different path than the one being
# operated on — and this output is a command the reader is invited to paste and run.
shquote() {
  local escaped=${1//\'/\'\\\'\'}
  printf "'%s'" "$escaped"
}

# warn_if_base_is_stale reports how far the new worktree's base is behind the remote default branch.
#
# A submodule worktree is created at the PINNED gitlink, not at the remote default branch, and git
# says nothing about the gap. That silence is the whole defect: a tree tens of commits stale reads
# exactly like a current one, so "this code is missing X" can be true of the pin and false upstream.
# Measured twice on the same issue (ksail#6203, pin 7ac8e7bb) — the second time it reached a public
# root-cause comment asserting a security hole that two merged PRs had already closed. A prose rule
# did not prevent either occurrence, because the moment you need it is the moment you have no reason
# to suspect anything. So the check is unconditional and its output lands at creation time.
#
# Advisory, never fatal: creating a worktree at the pin is legitimate (a monorepo-coordinated change
# pins deliberately), and an offline or restricted host must still be able to claim one.
warn_if_base_is_stale() {
  local repo="$1" wt="$2" default_ref default_branch behind remote_tip tipref
  # Ask the REMOTE for its current default branch. refs/remotes/origin/HEAD is local metadata written
  # at clone time and never refreshed, so once a repository's default moves (main → trunk) the stale
  # pointer makes this compare against a branch the remote no longer defaults to — and report "not
  # behind" while the tree is arbitrarily stale, which is precisely the silence this check removes.
  # `|| true`: with `set -o pipefail` a repo that has no origin at all (or an unreachable one) would
  # otherwise abort the whole claim on an advisory check that is explicitly allowed to fail.
  default_branch="$(bounded_remote "$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS" \
    git -C "$repo" ls-remote --symref origin HEAD 2>/dev/null |
    awk '$1 == "ref:" && $2 ~ /^refs\/heads\// { sub("^refs/heads/", "", $2); print $2; exit }' || true)"
  if [ -z "$default_branch" ]; then
    # Remote discovery FAILED, and that is not the same as "the default is probably main". The local
    # pointer and the conventional guess are exactly the stale sources this function was written to
    # stop trusting: if the remote default has moved, the old branch usually still exists and still
    # fetches, so comparing against it yields behind=0 and reports a current base for an arbitrarily
    # stale tree — the silent false-current this check exists to remove, reached by the fallback
    # rather than by the bug it replaced.
    #
    # Claiming still succeeds (advisory, never fatal); only the freshness VERDICT becomes UNKNOWN.
    base_freshness_unknown "origin/HEAD"
    return 0
  fi
  # The name came from the REMOTE, so it is untrusted input on a path that feeds `git fetch`. Passed
  # positionally, a name beginning with `-` is parsed as an OPTION, not a branch: a remote whose HEAD
  # symrefs to `refs/heads/--upload-pack=<cmd>` makes this run `git fetch … --upload-pack=<cmd>`, and
  # git honours it — an arbitrary-command primitive on the creation path of every worktree. The awk
  # above now requires the symref to live under refs/heads/, and this rejects anything that is not a
  # plain branch name. Rejection is advisory like every other failure here: UNKNOWN, never fatal.
  case "$default_branch" in
  -* | *[!A-Za-z0-9._/-]*)
    base_freshness_unknown "origin/HEAD"
    return 0
    ;;
  esac
  default_ref="origin/$default_branch"
  # Fetch into a PRIVATE per-invocation ref rather than reading FETCH_HEAD afterwards. FETCH_HEAD is
  # shared mutable state of "$repo" — the path every concurrent lane passes — so any other fetch there
  # (a sibling claim, branch-cleanup, submodule-init) between the fetch and the read replaces it, and
  # the comparison silently answers about the WRONG branch: measured as a stale tree reported with no
  # warning at all, which is exactly the false-current this check exists to remove.
  #
  # `+refs/heads/<b>:<tipref>` also removes two further defects of the positional form: the refspec is
  # what is fetched regardless of the repository's `remote.origin.fetch` mapping (the narrowed-refspec
  # case), and a leading `-` can no longer reach git's option parser even if the guard above is ever
  # loosened. `--no-recurse-submodules` because git defaults to on-demand recursion: on a superproject
  # with moved gitlinks — precisely the stale base this warns about — the advisory call would fetch
  # every changed submodule inside its timeout and degrade to UNKNOWN on the repo it exists for.
  # `--no-tags` for the same reason: this needs one commit, not the tag graph.
  tipref="refs/worktree-claim/tip-$$"
  if ! bounded_remote "$WORKTREE_CLAIM_REMOTE_TIMEOUT_SECS" \
    git -C "$repo" fetch --quiet --no-tags --no-recurse-submodules \
    origin "+refs/heads/$default_branch:$tipref" 2>/dev/null; then
    git -C "$repo" update-ref -d "$tipref" 2>/dev/null || true
    base_freshness_unknown "$default_ref"
    return 0
  fi
  # Compare against the tip THIS invocation fetched, never against refs/remotes/origin/*. A positional
  # `git fetch origin <branch>` retrieves the branch but leaves the tracking ref alone wherever the
  # repository's `remote.origin.fetch` mapping does not cover it — narrowed, customised, or a remote
  # added without one. origin/<branch> then stays frozen while resolving perfectly, so every guard here
  # passes and the ANSWER is silently wrong: measured on a stale origin/main with the remote three
  # commits ahead, this reported no gap at all. The explicit refspec above writes the tip into a ref
  # this call owns, so the value read back cannot disagree with what was retrieved, and — unlike
  # FETCH_HEAD — no concurrent fetch in "$repo" can overwrite it in between.
  #
  # Resolve the private ref this invocation just wrote, then delete it immediately — it is a scratch
  # value, not state any later run should inherit. Deleting BEFORE the emptiness test keeps the ref
  # from surviving the UNKNOWN path too.
  remote_tip="$(git -C "$repo" rev-parse --verify --quiet "$tipref^{commit}" 2>/dev/null)" || remote_tip=""
  git -C "$repo" update-ref -d "$tipref" 2>/dev/null || true
  if [ -z "$remote_tip" ]; then
    base_freshness_unknown "$default_ref"
    return 0
  fi
  # A FAILED rev-list is an unavailable comparison, not a current base. Folding it into `|| echo 0`
  # made the normalisation below accept it and the numeric test skip silently — reporting neither a
  # warning nor UNKNOWN, which is the same silent "looks current" this check exists to remove.
  if ! behind="$(git -C "$wt" rev-list --count "HEAD..$remote_tip" 2>/dev/null)"; then
    base_freshness_unknown "$default_ref"
    return 0
  fi
  # A non-integer (empty, or an error string) from a command that nonetheless SUCCEEDED must be
  # handled before the numeric test, or `[ "$behind" -gt 0 ]` fails OPEN inside an if and silently
  # skips the very warning this exists for. It takes the UNKNOWN path rather than normalising to 0:
  # folding it to 0 also stopped the fail-open, but it bought that by rendering an unestablished
  # comparison exactly like a current base — the same silence the FAILED-rev-list branch above
  # refuses, and the one this whole check exists to remove.
  case "$behind" in '' | *[!0-9]*)
    base_freshness_unknown "$default_ref"
    return 0
    ;;
  esac
  [ "$behind" -gt 0 ] || return 0
  echo "worktree-claim: WARNING base is $behind commit(s) behind $default_ref" >&2
  echo "worktree-claim:      This tree does NOT show current $default_ref. Anything you conclude here" >&2
  echo "worktree-claim:      about 'current behaviour' may already be changed or fixed upstream." >&2
  # The hint must not send the reader to `origin/<branch>`, which is the very ref the measurement
  # above refuses to trust — under a NARROWED `remote.origin.fetch` the tracking ref is not updated
  # by the fetch and stays frozen at its old value. It still resolves, so the rebase reports
  # "Current branch main is up to date." and leaves the tree exactly as stale as the warning just
  # said it was. Measured: 3 commits behind, old hint run, still 3 commits behind. That is the same
  # silent false-current this function exists to remove, reintroduced inside its own remedy — and
  # worse than a hard failure, because git agrees with the user and the warning reads as noise.
  #
  # A MOVED default is NOT a second instance of this, though it looks like one: the claim's fetch
  # carries the repository's configured refspec in addition to the command-line one, so an ordinary
  # consumer gains refs/remotes/origin/<newbranch> as a side effect and the old hint would have run
  # there. Only the narrowed-mapping case is real; the negative control below pins that distinction
  # so this comment cannot quietly generalise back.
  #
  # What was MEASURED is the fetched branch tip, so that is what must be rebased onto. FETCH_HEAD is
  # per-worktree and BOTH halves run in "$wt", so the value read back is the one just written there —
  # a fetch in "$repo" would reintroduce the shared-mutable-state trap the measurement avoids.
  echo "worktree-claim:      Rebase before analysing:  git -C $(shquote "$wt") fetch origin $(shquote "$default_branch") &&" >&2
  echo "worktree-claim:                                git -C $(shquote "$wt") rebase FETCH_HEAD" >&2
}

cmd_check() {
  local wt="$1" me="$2"
  [ -n "$me" ] || usage
  if [ ! -d "$wt" ]; then
    # No directory → nothing to squat; caller may create.
    echo "worktree-claim: free (path absent)"
    worktree_claim_finished=1
    exit 0
  fi
  local marker="$wt/$WORKTREE_CLAIM_MARKER_NAME"
  read_marker "$marker"
  if [ ! -e "$marker" ]; then
    local wt_real
    wt_real="$(cd "$wt" && pwd -P)" || fail "cannot resolve worktree path: $wt"
    unmarked_tree_is_idle "$wt_real" || exit 3
    echo "worktree-claim: free (no live marker, no live process)"
    worktree_claim_finished=1
    exit 0
  fi
  if [ -z "${MARKER_OWNER:-}" ] || [ -z "${MARKER_CREATED_AT:-}" ]; then
    fail "malformed ownership marker (owner and created_at are required): $marker"
  fi
  if [ "$MARKER_OWNER" = "$me" ]; then
    echo "worktree-claim: mine (owner=$MARKER_OWNER)"
    worktree_claim_finished=1
    exit 0
  fi
  local created_epoch now_epoch age
  created_epoch="$(worktree_claim_iso_to_epoch "$MARKER_CREATED_AT")" ||
    fail "unparseable ownership marker timestamp: $MARKER_CREATED_AT"
  now_epoch="$(date -u +%s)"
  age=$((now_epoch - created_epoch))
  if [ "$age" -ge "$WORKTREE_CLAIM_TTL_SECS" ]; then
    echo "worktree-claim: free (expired age=${age}s owner=$MARKER_OWNER)"
    worktree_claim_finished=1
    exit 0
  fi
  echo "worktree-claim: LIVE foreign claim owner=$MARKER_OWNER created_at=$MARKER_CREATED_AT age=${age}s — stand down" >&2
  exit 3
}

main() {
  [ $# -ge 1 ] || usage
  local mode="$1"
  shift
  case "$mode" in
    add)
      [ $# -eq 4 ] || usage
      cmd_add "$1" "$2" "$3" "$4"
      ;;
    check)
      [ $# -eq 2 ] || usage
      cmd_check "$1" "$2"
      ;;
    acquire)
      if [ $# -eq 4 ] && [ "$3" = "--serves" ]; then
        cmd_acquire "$1" "$2" "" "$4"
      else
        [ $# -eq 2 ] || usage
        cmd_acquire "$1" "$2"
      fi
      ;;
    mark)
      [ $# -eq 2 ] || usage
      cmd_mark "$1" "$2"
      ;;
    *)
      usage
      ;;
  esac
}

main "$@"
worktree_claim_finished=1
