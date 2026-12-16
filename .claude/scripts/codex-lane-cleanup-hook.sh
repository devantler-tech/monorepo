#!/usr/bin/env bash
# Start the Codex lane's own worktree clean-up when a Codex turn ends.
#
# Why this exists (monorepo#2831): Codex runs create task worktrees under
# <codex home>/worktrees/<task>/<repo> and never remove them. The lane's clean-up used to run at
# the start of each scheduled Codex run, and those runs stopped on 2026-12-05. The Codex goal
# threads that do the work now never run that step, so 150 to 230 folders (about 25 GiB) piled up
# a day and filled the 460 GiB internal disk within a day of each manual rescue (2026-12-15 and
# 2026-12-16). The maintainer's direction is that each lane cleans its own worktrees (2026-09-29,
# monorepo#3676). This makes the end of every Codex turn start that clean-up, through the
# repository's Codex Stop hook (.codex/hooks.json), whichever thread or automation the turn
# belongs to. It runs inside the Codex app's process tree, so it can read the folders on the
# external volume that a LaunchAgent may not.
#
# The rules that decide what may go live in codex-worktree-retention.sh: nothing in use, nothing
# written or committed within the window, nothing locked, nothing another worktree depends on,
# nothing on an open pull request's branch. A folder whose work is all on a remote goes after a
# day. When <codex home>/lane-cleanup/archive-dir names a folder on another volume, a folder that
# still holds work, or that git cannot read, is archived there, verified and then removed after
# 3 idle days (the maintainer's choice of 2026-12-16 on monorepo#2831); without that file it is kept.
#
# Usage: codex-lane-cleanup-hook.sh      (as a Codex Stop hook, with the hook's JSON on stdin)
#
# It returns at once and prints nothing on stdout: a Stop hook's stdout must be empty or JSON, and
# its exit code 2 would make Codex continue the turn. At most once per interval, and never while
# an earlier clean-up still runs, it starts `codex-worktree-retention.sh apply <min_age>` detached
# from the turn, appending its output to <codex home>/lane-cleanup/worktree-retention.log.
#
# Exit: always 0. A clean-up that cannot start must never hold up or change the turn; the reason
# goes to the log instead.
#
# Environment (all optional):
#   CODEX_LANE_CLEANUP_HOME       the Codex home; default ${CODEX_HOME:-$HOME/.codex}
#   CODEX_LANE_CLEANUP_INTERVAL   minutes between two starts; default 60
#   CODEX_LANE_CLEANUP_MIN_AGE    the retention's min_age; default 24h
#   CODEX_LANE_CLEANUP_RETENTION  the retention script; default codex-worktree-retention.sh beside
#                                 this one
# The archive folder is host configuration, so it lives in <codex home>/lane-cleanup/archive-dir
# (one absolute path), not in this repository.
set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || script_dir=''

# Codex writes the hook's input to stdin. Read it all, so the writer never meets a closed pipe.
cat >/dev/null 2>&1 || :

# lock_owner_alive <lock dir> succeeds while the clean-up that took the lock still runs. A lock
# without a pid is young only for a minute: that is the gap between taking it and starting the job.
# One older than 6 hours is stale whatever its pid says: a clean-up that died with the machine
# leaves its pid behind, and after a restart another process may hold that pid for good, which
# would stop every clean-up after it. A clean-up still running then overlaps the next, which is safe.
lock_owner_alive() {
  local pid
  pid=$(cat "$1/pid" 2>/dev/null) || pid=''
  case "$pid" in
  '' | *[!0-9]*) [ -n "$(find "$1" -prune -mmin -1 -print 2>/dev/null)" ] ;;
  *) kill -0 "$pid" 2>/dev/null && [ -n "$(find "$1" -prune -mmin -360 -print 2>/dev/null)" ] ;;
  esac
}

# take_lock <lock dir> succeeds when this invocation now holds the lock. A lock left by a clean-up
# that died is replaced only under a second, short-lived guard, and only after checking again under
# it. The lock only limits load: shell tools have no atomic "remove if still stale", so a rare
# interleaving around a dead turn's guard can still start a second clean-up. That is harmless:
# codex-worktree-retention.sh is safe when runs overlap (each archives to a file only it owns, and
# re-reads everything before it removes), as it must be anyway, since a manual or backstop run can
# overlap the hook's at any time.
take_lock() {
  local lock=$1 guard=$1.takeover got=1
  mkdir "$lock" 2>/dev/null && return 0
  lock_owner_alive "$lock" && return 1
  if ! mkdir "$guard" 2>/dev/null; then
    # A guard older than a minute was left by a turn that died while taking over. Clear it, but
    # do not take over in the same turn: a later turn will.
    if [ -n "$(find "$guard" -prune -mmin +1 -print 2>/dev/null)" ]; then rmdir "$guard" 2>/dev/null; fi
    return 1
  fi
  if mkdir "$lock" 2>/dev/null; then
    got=0
  elif ! lock_owner_alive "$lock"; then
    rm -rf -- "$lock" 2>/dev/null && mkdir "$lock" 2>/dev/null && got=0
  fi
  rmdir "$guard" 2>/dev/null
  return "$got"
}

main() {
  local home state log stamp lock interval min_age retention archive=''
  if [ -n "${CODEX_LANE_CLEANUP_HOME:-}" ]; then
    home=$CODEX_LANE_CLEANUP_HOME
  elif [ -n "${CODEX_HOME:-}" ]; then
    home=$CODEX_HOME
  elif [ -n "${HOME:-}" ]; then
    home=$HOME/.codex
  else
    return 0
  fi
  state=$home/lane-cleanup
  mkdir -p "$state" 2>/dev/null || return 0
  log=$state/worktree-retention.log
  stamp=$state/last-start
  lock=$state/running
  interval=${CODEX_LANE_CLEANUP_INTERVAL:-60}
  case "$interval" in '' | *[!0-9]*) interval=60 ;; esac
  min_age=${CODEX_LANE_CLEANUP_MIN_AGE:-24h}
  retention=${CODEX_LANE_CLEANUP_RETENTION:-${script_dir:+$script_dir/codex-worktree-retention.sh}}
  if [ -f "$state/archive-dir" ]; then IFS= read -r archive <"$state/archive-dir" || :; fi

  # Once per interval is enough: every turn of every thread ends here.
  if [ -e "$stamp" ] && [ -n "$(find "$stamp" -prune -mmin -"$interval" -print 2>/dev/null)" ]; then
    return 0
  fi
  take_lock "$lock" || return 0
  # Another turn may have started one between the check above and taking the lock.
  if [ -e "$stamp" ] && [ -n "$(find "$stamp" -prune -mmin -"$interval" -print 2>/dev/null)" ]; then
    rmdir "$lock" 2>/dev/null
    return 0
  fi
  touch "$stamp" 2>/dev/null || :

  # Keep the log to two files of about 5 MB.
  if [ -n "$(find "$log" -prune -size +10240 -print 2>/dev/null)" ]; then
    mv -f -- "$log" "$log.1" 2>/dev/null || :
  fi
  printf '\n===== %s  codex lane clean-up (min_age %s, archive %s) =====\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$min_age" "${archive:-none}" >>"$log" 2>/dev/null
  if [ -z "$retention" ] || [ ! -f "$retention" ]; then
    printf 'codex-lane-cleanup-hook: cannot start: the retention script %s is missing\n' \
      "${retention:-(unresolved)}" >>"$log" 2>/dev/null
    rmdir "$lock" 2>/dev/null
    return 0
  fi

  # Detach: its own process group (job control) and no hang-up, so the end of the turn or of the
  # session does not stop it, and no working directory inside a worktree it may judge. The job
  # writes its own pid into the lock first, and at the end releases the lock only while that pid
  # is still the one in it. It sweeps the same home this hook keeps its state in.
  cd / || :
  set -m
  # shellcheck disable=SC2016 # The single quotes are the inner script; its $1..$4 are its arguments.
  CODEX_WORKTREE_RETENTION_HOME=$home CODEX_WORKTREE_RETENTION_ARCHIVE_DIR=$archive nohup /bin/bash -c '
    printf "%s\n" "$$" >"$4/pid"
    /bin/bash "$1" apply "$2" >>"$3" 2>&1
    if [ "$(cat "$4/pid" 2>/dev/null)" = "$$" ]; then rm -rf -- "$4"; fi' \
    codex-lane-cleanup "$retention" "$min_age" "$log" "$lock" </dev/null >/dev/null 2>&1 &
  set +m
  return 0
}

# Nothing it does may reach stdout or set its exit code.
(main) >/dev/null 2>&1 || :
exit 0
