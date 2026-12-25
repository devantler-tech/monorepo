#!/usr/bin/env bash
# Sweep abandoned per-session worktrees across the monorepo AND every initialised
# submodule, in one invocation. This is the entry point the scheduled LaunchAgent and
# every run's pre-flight call; worktree-cleanup.sh holds the per-repo safety contract.
#
# Usage: worktree-cleanup-all.sh [dry-run|apply] [min_age_hours] [salvage_age_hours] [--lane claude|codex]
#   dry-run (default) — report only
#   apply             — reap, recording every removal to a timestamped manifest
#   salvage_age_hours (default 336 = 14 days; 0 = off) — preserve abandoned work to
#     refs/salvaged/* and then reap, so the sweep converges (#2831; see worktree-cleanup.sh)
#   --lane (default claude) — whose worktrees to sweep. Each lane sweeps ONLY its own roots
#     (maintainer direction 2026-09-29: "Claude runs should clean up claude, and Codex runs
#     should clean up codex." — #3676):
#       claude — <repo>/.claude/worktrees of the monorepo and every submodule (and each
#                submodule's claude/* worktrees in the monorepo's, #4922)
#       codex  — <repo>/.codex/worktrees of the monorepo and every submodule (and each
#                submodule's worktrees in the monorepo's), plus the monorepo's worktrees in
#                the Codex app's worktree dir
#                (WORKTREE_CLEANUP_CODEX_APP_ROOT, default ~/.codex/worktrees)
#
# Manifests live OUTSIDE the repository (they name local paths and branches and must
# never be committed): ~/.claude/worktree-cleanup-manifests/<repo>-<utc>.tsv for the claude
# lane, and the codex/ subdirectory of it for the codex lane, so the two never share a file.
#
# Before each worktree root it sweeps, in either lane, it also sweeps worktrees NESTED in the
# submodules of that root's session worktrees (<session>/<sub>/.claude/worktrees/*), with salvage
# off (#3673). That is where the per-run worktree helper puts a run's worktree for a submodule,
# whichever lane the session belongs to (#3713).
#
# The claude lane then sweeps leaked `agent-claim/<issue>` tips whose issue is closed, in every
# Portfolio-map repository, at most once a day (#3590; see claim_sweep_portfolio below).
set -uo pipefail

# Resolve each target from its own metadata, never the launching shell's Git state.
# Children inherit the cleared environment, including the per-repository cleanup.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX GIT_NAMESPACE GIT_CEILING_DIRECTORIES

# Positional arguments keep their old meaning and order; --lane may appear anywhere. An empty
# positional still means its default, as it did before the lane selector existed.
LANE=claude
P1=""
P2=""
P3=""
npos=0
while [ "$#" -gt 0 ]; do
  case "$1" in
  --lane)
    [ "$#" -ge 2 ] || {
      printf 'worktree-cleanup-all: --lane needs a value (claude or codex)\n' >&2
      exit 2
    }
    LANE=$2
    shift 2
    continue
    ;;
  --lane=*)
    LANE=${1#--lane=}
    shift
    continue
    ;;
  esac
  npos=$((npos + 1))
  case "$npos" in
  1) P1=$1 ;;
  2) P2=$1 ;;
  3) P3=$1 ;;
  *)
    printf "worktree-cleanup-all: unexpected argument '%s'\n" "$1" >&2
    exit 2
    ;;
  esac
  shift
done
MODE=${P1:-dry-run}
MIN_AGE_HOURS=${P2:-24}
SALVAGE_AGE_HOURS=${P3:-336}

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SUT="$SCRIPT_DIR/worktree-cleanup.sh"
[ -x "$SUT" ] || {
  printf 'worktree-cleanup-all: missing %s\n' "$SUT" >&2
  exit 2
}
# The nested pass honours a parent session's ownership marker with the same rules the
# per-repo sweep applies to the parent itself.
# shellcheck source=worktree-claim-lib.shlib
. "$SCRIPT_DIR/worktree-claim-lib.shlib" ||
  {
    printf 'worktree-cleanup-all: cannot load shared claim protocol\n' >&2
    exit 2
  }

# Validate arguments HERE, not only in the per-repo script. If no repository happens to
# have a .claude/worktrees/ directory, every per-repo call returns before validating,
# and a malformed launcher invocation (`worktree-cleanup-all.sh alpply 24`) would print
# "done" and exit 0 — a misconfigured scheduled job that looks healthy.
case "$MODE" in
apply | dry-run) ;;
*)
  printf "worktree-cleanup-all: invalid MODE '%s' (expected 'apply' or 'dry-run')\n" \
    "$MODE" >&2
  exit 2
  ;;
esac
case "$MIN_AGE_HOURS" in
'' | *[!0-9]*)
  printf "worktree-cleanup-all: min_age_hours must be a non-negative integer, got '%s'\n" \
    "$MIN_AGE_HOURS" >&2
  exit 2
  ;;
esac
case "$SALVAGE_AGE_HOURS" in
'' | *[!0-9]*)
  printf "worktree-cleanup-all: salvage_age_hours must be a non-negative integer, got '%s'\n" \
    "$SALVAGE_AGE_HOURS" >&2
  exit 2
  ;;
esac
case "$LANE" in
claude | codex) ;;
*)
  printf "worktree-cleanup-all: invalid --lane '%s' (expected 'claude' or 'codex')\n" "$LANE" >&2
  exit 2
  ;;
esac

# Resolve the reviewed consumer's portfolio before visiting any submodule checkout.
# Reading parent metadata is allowed; Git commands inside an excluded child are not.
PORTFOLIO_CONTRACT="$SCRIPT_DIR/../../AGENTS.md"
PORTFOLIO_REPOS=$(awk '
  /^## Portfolio map$/ { in_map=1; found=1; next }
  in_map && /^## / { in_map=0 }
  in_map && /^\|/ {
    n=split($0, col, "|")
    if (n >= 4 && col[3] ~ /^[[:space:]]*`devantler-tech\// &&
        index(col[3], "**archived ") == 0) {
      repo=col[3]; sub(/^[[:space:]]*`devantler-tech\//, "", repo)
      sub(/`.*$/, "", repo); print repo
    }
  }
  END { if (!found) exit 2 }
' "$PORTFOLIO_CONTRACT" 2>/dev/null)
portfolio_rc=$?
if [ "$portfolio_rc" -ne 0 ] || [ -z "$PORTFOLIO_REPOS" ]; then
  printf 'worktree-cleanup-all: cannot resolve the reviewed Portfolio map\n' >&2
  exit 2
fi

# 0: mapped portfolio URL; 1: known exclusion; 2: unknown metadata.
portfolio_url_state() {
  local url=$1 slug owner repo
  case "$url" in
  https://github.com/*) slug=${url#https://github.com/} ;;
  git@github.com:*) slug=${url#git@github.com:} ;;
  *) return 2 ;;
  esac
  slug=${slug%.git}
  case "$slug" in
  */*)
    owner=${slug%%/*}
    repo=${slug#*/}
    ;;
  *) return 2 ;;
  esac
  case "$owner" in '' | *[!a-zA-Z0-9_.-]*) return 2 ;; esac
  case "$repo" in
  '' | *[!a-zA-Z0-9_.-]*) return 2 ;;
  esac
  [ "$owner" = devantler-tech ] || return 1
  while IFS= read -r slug; do
    [ "$repo" = "$slug" ] && return 0
  done <<<"$PORTFOLIO_REPOS"
  return 1
}

# excluded_submodule_present <parent> <submodule path> <submodule name> — 0 when anything of an
# out-of-portfolio submodule exists in this worktree, or that cannot be told; 1 when nothing
# does. A declaration alone keeps nothing (#3828): the monorepo always declares such
# submodules, so keeping on the declaration kept every session worktree and the root sweep
# reaped nothing. Presence is read from the parent only — whether the path holds any entry,
# and whether the parent's own git directory stores a repository for it. Nothing inside the
# excluded repository is opened or handed to git.
excluded_submodule_present() {
  local parent=$1 child="$1/$2" name=$3 entry gitdir
  [ ! -L "$child" ] || return 0
  if [ -e "$child" ]; then
    [ -d "$child" ] || return 0
    entry=$(find "$child" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) || return 0
    [ -z "$entry" ] || return 0
  fi
  # The name becomes a path component below the git directory; one that could leave it is
  # not something this check can answer for.
  case "/$name/" in // | */../* | */./*) return 0 ;; esac
  gitdir=$(git -C "$parent" rev-parse --absolute-git-dir 2>/dev/null) || return 0
  [ -n "$gitdir" ] || return 0
  if [ -e "$gitdir/modules/$name" ] || [ -L "$gitdir/modules/$name" ]; then return 0; fi
  return 1
}

# Collect only eligible paths in ELIGIBLE. 'submodule foreach' enters every populated child
# before its owner can be checked, so recursive discovery uses parent metadata.
eligible_submodules() {
  local parent=$1 recursive=$2 retain=${3:-$1} raw get_rc probe probe_rc record key sub url url_rc state
  local child real stage stage_rc index entry indexed_path matches name
  index=$(git -C "$parent" -c core.quotePath=false ls-files --stage 2>/dev/null) || {
    printf 'worktree-cleanup-all: unknown submodule eligibility (cannot read the index)\n' >&2
    return 2
  }
  if [ -L "$parent/.gitmodules" ] ||
    { [ -e "$parent/.gitmodules" ] && [ ! -f "$parent/.gitmodules" ]; }; then
    printf 'worktree-cleanup-all: unknown submodule eligibility (unsafe metadata file)\n' >&2
    return 2
  fi
  if [ ! -f "$parent/.gitmodules" ]; then
    if grep -q '^160000 ' <<<"$index"; then
      printf 'worktree-cleanup-all: unknown submodule eligibility (gitlinks lack metadata)\n' >&2
      return 2
    fi
    return 0
  fi
  raw=$(git -C "$parent" config -f "$parent/.gitmodules" \
    --get-regexp '^submodule\..*\.path$' 2>/dev/null)
  get_rc=$?
  probe=$(git -C "$parent" config -f "$parent/.gitmodules" --list 2>/dev/null)
  probe_rc=$?
  if [ "$probe_rc" -ne 0 ] || { [ "$get_rc" -ne 0 ] && [ -n "$probe" ]; }; then
    printf 'worktree-cleanup-all: cannot list its submodules — .gitmodules is unreadable or malformed\n' >&2
    return 2
  fi
  # Git's recursive status gates use the index too. Every gitlink needs exactly
  # one metadata entry before any child may be visited, even after metadata deletion.
  while IFS= read -r entry; do
    case "$entry" in 160000\ *) ;; *) continue ;; esac
    indexed_path=${entry#*$'\t'}
    matches=0
    while IFS= read -r record; do
      [ "${record#* }" != "$indexed_path" ] || matches=$((matches + 1))
    done <<<"$raw"
    if [ "$matches" -ne 1 ]; then
      printf 'worktree-cleanup-all: unknown submodule eligibility (missing or ambiguous path metadata)\n' >&2
      return 2
    fi
  done <<<"$index"
  while IFS= read -r record; do
    [ -n "$record" ] || continue
    key=${record%% *}
    sub=${record#* }
    url=$(git -C "$parent" config -f "$parent/.gitmodules" --get-all "${key%.path}.url" 2>/dev/null)
    url_rc=$?
    if [ "$url_rc" -ne 0 ] || [ "$(printf '%s\n' "$url" | grep -c .)" -ne 1 ]; then
      printf 'worktree-cleanup-all: unknown submodule eligibility (missing or ambiguous URL)\n' >&2
      return 2
    fi
    portfolio_url_state "$url"
    state=$?
    case "$state" in
    1)
      if [ "$recursive" -eq 0 ]; then
        printf '### SKIP %s (outside the reviewed Portfolio map)\n' "$sub" >&2
      elif
        name=${key#submodule.}
        excluded_submodule_present "$parent" "$sub" "${name%.path}"
      then
        printf '### SKIP %s (outside the reviewed Portfolio map)\n' "$sub" >&2
        retain_parent "$retain"
      else
        printf '### SKIP %s (outside the reviewed Portfolio map; not checked out here)\n' "$sub" >&2
      fi
      continue
      ;;
    2)
      printf 'worktree-cleanup-all: unknown submodule eligibility (unrecognized URL)\n' >&2
      return 2
      ;;
    esac
    child="$parent/$sub"
    if [ "$recursive" -eq 0 ]; then
      ELIGIBLE="${ELIGIBLE}$child"$'\n'
      continue
    fi
    [ -e "$child" ] || continue
    if [ -L "$child" ]; then
      printf '### SKIP %s (submodule path is a symlink — refusing to follow it)\n' "$sub" >&2
      continue
    fi
    # An unpopulated submodule is an empty directory. Git would resolve its index
    # from the parent, so do not recurse until the child has its own repository.
    [ -e "$child/.git" ] || continue
    real=$(cd "$child" 2>/dev/null && pwd -P) || return 2
    case "$real" in
    "$parent"/?*) ;;
    *)
      printf '### SKIP %s (escapes its session worktree)\n' "$sub" >&2
      continue
      ;;
    esac
    stage=$(git -C "$parent" ls-files --stage -- ":(literal)$sub" 2>/dev/null)
    stage_rc=$?
    [ "$stage_rc" -eq 0 ] || return 2
    if [ "$(printf '%s\n' "$stage" | grep -c .)" -ne 1 ] ||
      [ "$(printf '%s' "$stage" | cut -f2-)" != "$sub" ] ||
      [ "$(printf '%s' "$stage" | cut -c1-6)" != 160000 ]; then
      printf '### SKIP %s (not a gitlink in the index — not a portfolio submodule)\n' "$sub" >&2
      continue
    fi
    ELIGIBLE="${ELIGIBLE}$real"$'\n'
    eligible_submodules "$real" 1 "$retain" || return 2
  done <<<"$raw"
  return 0
}

# Repo root. WORKTREE_CLEANUP_ROOT lets the script run from outside the checkout
# (the scheduled launcher does exactly that); otherwise it is two levels up from
# .claude/scripts.
if [ -n "${WORKTREE_CLEANUP_ROOT:-}" ]; then
  ROOT=$(cd "$WORKTREE_CLEANUP_ROOT" 2>/dev/null && pwd -P) ||
    {
      printf 'worktree-cleanup-all: WORKTREE_CLEANUP_ROOT not a directory: %s\n' \
        "$WORKTREE_CLEANUP_ROOT" >&2
      exit 2
    }
else
  ROOT=$(cd "$SCRIPT_DIR/../.." && pwd -P)
fi
# When this script runs from inside a session worktree, sweep the MAIN checkout, not
# the worktree copy — otherwise the sweep only ever sees its own nested tree.
case "$ROOT" in
*/.claude/worktrees/*) ROOT=${ROOT%%/.claude/worktrees/*} ;;
esac
# Use rev-parse's OUTPUT, not just its status. It walks upward, so a root pointing at
# some subdirectory of the checkout passes the check while ROOT stays wrong — the
# wrapper then finds no worktree dir and no .gitmodules, prints "done" and exits 0
# having swept nothing.
ROOT_TOPLEVEL=$(git -C "$ROOT" rev-parse --show-toplevel 2>/dev/null) ||
  {
    printf 'worktree-cleanup-all: not a git repository: %s\n' "$ROOT" >&2
    exit 2
  }
ROOT_TOPLEVEL=$(cd "$ROOT_TOPLEVEL" && pwd -P) ||
  {
    printf 'worktree-cleanup-all: cannot resolve toplevel of %s\n' "$ROOT" >&2
    exit 2
  }
if [ "$ROOT_TOPLEVEL" != "$ROOT" ]; then
  printf 'worktree-cleanup-all: %s is not a repository root (its root is %s) — using the root\n' \
    "$ROOT" "$ROOT_TOPLEVEL" >&2
  ROOT="$ROOT_TOPLEVEL"
fi
# A linked worktree the rewrite above cannot see — a Codex run's own checkout, which may not
# even sit under the main checkout — names its main checkout through its common git
# directory. Sweep that. A layout that proves nothing (a submodule's modules/ gitdir, a
# separate git dir) leaves ROOT as it was.
if ! COMMON=$(git -C "$ROOT" rev-parse --git-common-dir 2>/dev/null) ||
  ! COMMON=$(cd "$ROOT" && cd "$COMMON" && pwd -P); then
  printf 'worktree-cleanup-all: cannot resolve the common git directory of %s\n' "$ROOT" >&2
  exit 2
fi
case "$COMMON" in
*/.git)
  MAIN=${COMMON%/.git}
  if ! MAIN_TOPLEVEL=$(git -C "$MAIN" rev-parse --show-toplevel 2>/dev/null) ||
    ! MAIN_TOPLEVEL=$(cd "$MAIN_TOPLEVEL" && pwd -P); then
    MAIN_TOPLEVEL=""
  fi
  if [ "$MAIN" != "$ROOT" ] && [ "$MAIN_TOPLEVEL" = "$MAIN" ]; then
    printf 'worktree-cleanup-all: %s is a linked worktree — using its main checkout %s\n' \
      "$ROOT" "$MAIN" >&2
    ROOT=$MAIN
  fi
  ;;
esac

MANIFEST_DIR="$HOME/.claude/worktree-cleanup-manifests"
[ "$LANE" = claude ] || MANIFEST_DIR="$MANIFEST_DIR/$LANE"
mkdir -p "$MANIFEST_DIR" || {
  printf 'cannot create %s\n' "$MANIFEST_DIR" >&2
  exit 2
}
TS=$(date -u +%Y%m%dT%H%M%SZ)
CODEX_APP_ROOT=${WORKTREE_CLEANUP_CODEX_APP_ROOT:-$HOME/.codex/worktrees}

printf '=== worktree-cleanup-all  lane=%s  mode=%s  min_age=%sh  salvage_age=%sh  root=%s ===\n' \
  "$LANE" "$MODE" "$MIN_AGE_HOURS" "$SALVAGE_AGE_HOURS" "$ROOT"

# nested_failed <what> — a nested pass failed. Say so, keep going, and exit 2 at the end: the
# failure is confined to one session worktree, and 2 is this directory's UNKNOWN code, where
# the per-repo script's own exit code could read as a finding (1).
NESTED_FAILED=0
# Session worktrees the per-repo sweep must keep, one physical path per line: a nested pass
# left recovery refs in them that could not be handed off (see handoff_reaped_refs).
RETAIN=""
# retain_parent <physical session worktree> — keep it this run. Every nested-pass failure that
# stops before handoff_reaped_refs has run for all of its submodules calls this: refs/reaped
# left by an earlier run may still be inside it, and nothing has verified a durable copy.
retain_parent() { RETAIN="${RETAIN}$1"$'\n'; }
nested_failed() {
  printf 'worktree-cleanup-all: %s — continuing; this run will exit non-zero\n' "$1" >&2
  NESTED_FAILED=2
}

# repository_sweep_ready <repo_path> [abort|continue] — identity must be established
# before either nested or ordinary worktree enumeration (#4303). A shared Codex root
# exists even for an uninitialised child, where Git otherwise walks up to its parent.
# Returns 0 for the requested repository or 1 when it must be skipped. Unreadable
# metadata exits 2 in abort mode; continue mode records that failure and returns 1.
repository_sweep_ready() {
  local path=$1 on_fail=${2:-abort} toplevel expected
  # NOTE: no early return for a missing .claude/worktrees. The per-repo script reports a
  # missing root itself, and the wrapper is the only way it is ever invoked. A path that is
  # not a repository at all is handled by the toplevel check below (it resolves to the
  # parent, so the mismatch SKIPs it) rather than by a guard that pre-empts that report.
  # Only sweep a repo whose toplevel resolves to ITSELF. A submodule with broken
  # worktree isolation resolves into the main checkout, and sweeping through that
  # alias would operate on the wrong tree (AGENTS.md, Execution model).
  # These ABORT rather than `return 0`. A repository that has a .claude/worktrees/ but
  # whose metadata cannot be read is an infrastructure failure, and silently skipping it
  # let the scheduled wrapper print "done" and exit 0 with that repo never swept. A nested
  # pass (on_fail=continue) records the failure instead, for the reason given further down.
  toplevel=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null) || {
    if [ "$on_fail" = continue ]; then
      nested_failed "cannot resolve repository at $path"
      return 1
    fi
    printf 'worktree-cleanup-all: ABORTING — cannot resolve repository at %s\n' "$path" >&2
    exit 2
  }
  expected=$(cd "$path" && pwd -P) || {
    if [ "$on_fail" = continue ]; then
      nested_failed "cannot resolve physical path of $path"
      return 1
    fi
    printf 'worktree-cleanup-all: ABORTING — cannot resolve physical path of %s\n' "$path" >&2
    exit 2
  }
  if [ "$toplevel" != "$expected" ]; then
    # Both conditions land here and both must SKIP, but they are NOT the same finding
    # and their remedies are opposite, so they are reported apart. Discriminate on the
    # path's OWN git metadata (a directory for a plain repo, a gitdir FILE for a
    # submodule): absent means there is nothing checked out here and the toplevel
    # merely resolved up to the parent; present means a real repository is aliased
    # somewhere else, which is the dangerous case.
    if [ ! -e "$path/.git" ]; then
      printf '\n### SKIP %s (not initialised: no git metadata; toplevel resolved to %s)\n' \
        "$path" "$toplevel"
      printf '###      remedy: .claude/scripts/submodule-init.sh %s\n' "$path"
    else
      printf '\n### SKIP %s (broken isolation: toplevel=%s)\n' "$path" "$toplevel"
      printf '###      remedy: repair this submodule in place — sessions editing here collide in one tree\n'
    fi
    return 1
  fi
  return 0
}

sweep() { # <repo_path> [worktree_root, empty = worktree-cleanup.sh's default] [salvage_age_hours] [abort|continue]
  local path=$1 wt_root=${2:-} salvage=${3:-$SALVAGE_AGE_HOURS} on_fail=${4:-abort} label
  repository_sweep_ready "$path" "$on_fail" || return 0
  # "$ROOT" is QUOTED: unquoted it is a glob pattern, so a root path containing
  # [, * or ? would strip the wrong prefix (or none) and mislabel the manifest.
  local rel=${path#"$ROOT"/}
  if [ "$path" = "$ROOT" ]; then
    rel="(root)"
    label=monorepo
  else
    # A nested pass's path runs through a lane's worktree root: .claude/worktrees/ or
    # .codex/worktrees/ (the root's, or a submodule's), or the Codex app's worktree dir outside
    # the checkout, whose path stays absolute. Drop those segments and the leading slash: a
    # leading dot or slash would make every such manifest a hidden file or an absolute path.
    case "$rel" in
    /* | *.claude/worktrees/* | *.codex/worktrees/*)
      label="nested-$(printf '%s' "${rel#/}" |
        sed -e 's#\.claude/worktrees/##g' -e 's#\.codex/worktrees/##g' | tr '/' '-')"
      ;;
    *) label=$(printf '%s' "$rel" | tr '/' '-') ;;
    esac
  fi
  if [ -n "$wt_root" ]; then
    printf '\n### %s  [%s]\n' "$rel" "$wt_root"
  else printf '\n### %s\n' "$rel"; fi
  # The per-repository cleanliness gates inspect descendants. Retain candidates
  # containing excluded repositories BEFORE those gates can enter them, in either lane.
  local scope_root=${wt_root:-$path/.claude/worktrees} registered candidate candidate_real
  if [ -d "$scope_root" ]; then
    scope_root=$(cd "$scope_root" && pwd -P) || {
      if [ "$on_fail" = continue ]; then
        nested_failed "cannot resolve worktree root $scope_root"
        return 0
      fi
      printf 'worktree-cleanup-all: ABORTING — cannot resolve worktree root %s\n' "$scope_root" >&2
      exit 2
    }
    registered=$(git -C "$path" worktree list --porcelain 2>/dev/null) || {
      if [ "$on_fail" = continue ]; then
        nested_failed "cannot list worktrees of $path"
        return 0
      fi
      printf 'worktree-cleanup-all: ABORTING — cannot list worktrees of %s\n' "$path" >&2
      exit 2
    }
    while IFS= read -r candidate; do
      case "$candidate" in worktree\ *) candidate=${candidate#worktree } ;; *) continue ;; esac
      candidate_real=$(cd "$candidate" 2>/dev/null && pwd -P) || continue
      case "$candidate_real" in "$scope_root"/?*) ;; *) continue ;; esac
      ELIGIBLE=""
      if ! eligible_submodules "$candidate_real" 1; then
        retain_parent "$candidate_real"
        nested_failed "unknown submodule eligibility in a cleanup candidate"
      fi
    done <<<"$registered"
  fi
  # Capture the sweep's OWN status, not the pipeline's tail. An infrastructure abort
  # (lsof, worktree list, manifest write) must not be reported as a successful sweep by
  # the scheduled entrypoint — and must stop the run rather than continuing into the
  # remaining repositories, since the same failure very likely applies to them too. Only a
  # sweep that finished and kept worktrees it could not judge lets the run go on (below).
  # The root is always passed explicitly, so an inherited WORKTREE_CLEANUP_WT_ROOT can never
  # point one lane's sweep at another lane's root.
  local out rc
  out=$(WORKTREE_CLEANUP_WT_ROOT="$wt_root" WORKTREE_CLEANUP_RETAIN="$RETAIN" \
    WORKTREE_CLEANUP_BRANCH_NAMESPACE="$BRANCH_NAMESPACE" \
    "$SUT" "$path" "$MANIFEST_DIR/$label-$TS.tsv" "$MODE" "$MIN_AGE_HOURS" "$salvage" 2>&1)
  rc=$?
  # dry-run writes no manifest, so its per-worktree REAP/KEEP lines are the ONLY record
  # of what an apply run would touch — never truncate them. apply has the manifest, so
  # a summary is enough there.
  # On FAILURE always print the full output. The summary is the last few lines, but an
  # abort's reason is on stderr somewhere above it — truncating to `tail -3` hid exactly
  # the message needed to diagnose a failing scheduled run (observed: the log showed the
  # repo heading and then nothing but a non-zero exit).
  if [ "$MODE" = "dry-run" ] || [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out"
  else
    printf '%s\n' "$out" | tail -3
  fi
  if [ "$rc" -ne 0 ]; then
    # A sweep that judged every worktree and only then reports some as "kept unexamined" has
    # finished: those stay, and nothing says the other repositories share the problem. Stopping
    # here kept every submodule from being swept for five days (#4303). The run goes on and
    # still exits 2. The summary line is printed only after the last worktree, so a sweep that
    # died part-way never matches.
    if grep -q '^worktree-cleanup: mode=' <<<"$out" &&
      grep -q '^worktree-cleanup: UNKNOWN .*kept unexamined' <<<"$out"; then
      nested_failed "sweep of $rel kept worktrees it could not judge (exit $rc)"
      return 0
    fi
    # A nested pass's failure is confined to one session worktree's own submodule
    # repository. Aborting on it would stop every later sweep, root included, on every
    # run until someone repaired that one repository, and the disk would fill again. Its
    # worktrees stay (the root sweep keeps the parent that holds them), the run goes on,
    # and the wrapper still exits non-zero at the end so the failure is never silent.
    if [ "$on_fail" = continue ]; then
      nested_failed "sweep of $rel failed (exit $rc)"
      return 0
    fi
    printf 'worktree-cleanup-all: ABORTING — sweep of %s failed (exit %d)\n' "$rel" "$rc" >&2
    exit "$rc"
  fi
}

# nested_live_cwds — refresh the working directory of every live process. A
# snapshot from an earlier session worktree may be stale by the time a later
# nested sweep starts. An empty or failed read must never permit a sweep.
NESTED_LIVE=""
nested_live_cwds() {
  local raw
  raw=$(lsof -a -d cwd -F n 2>/dev/null) || return 1
  NESTED_LIVE=$(printf '%s\n' "$raw" | sed -n 's/^n//p' | sort -u)
  [ -n "$NESTED_LIVE" ] || return 1
}

nested_session_is_live() { # <physical session worktree>
  local wt_real=$1 cwd
  while IFS= read -r cwd; do
    [ -n "$cwd" ] || continue
    if [ "$cwd" = "$wt_real" ] || [ "${cwd#"$wt_real"/}" != "$cwd" ]; then return 0; fi
  done <<<"$NESTED_LIVE"
  return 1
}

# github_slug <url> — print the owner/repository a GitHub URL names. Fails for any other URL.
github_slug() {
  local url
  case "$1" in
  https://github.com/*) url=${1#https://github.com/} ;;
  ssh://git@github.com/*) url=${1#ssh://git@github.com/} ;;
  git@github.com:*) url=${1#git@github.com:} ;;
  *) return 1 ;;
  esac
  url=${url%.git}
  case "$url" in
  */*/* | /* | */) return 1 ;;
  */*) printf '%s\n' "$url" ;;
  *) return 1 ;;
  esac
}

# submodule_slug <checkout> <submodule path> — print the owner/repository that the checkout's
# .gitmodules records for the submodule at that path. Fails unless exactly one entry has that
# path and its URL is a GitHub one.
submodule_slug() {
  local file="$1/.gitmodules" want=$2 record key path found="" url
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS= read -r record; do
    key=${record%% *}
    path=${record#* }
    [ "$path" = "$want" ] || continue
    [ -z "$found" ] || return 1
    found=${key%.path}
  done < <(git config -f "$file" --get-regexp '^submodule\..*\.path$' 2>/dev/null)
  [ -n "$found" ] || return 1
  url=$(git config -f "$file" --get "$found.url" 2>/dev/null) || return 1
  github_slug "$url"
}

# current_submodule_path <repo> <session worktree> <submodule path> — print where <repo> has
# that submodule today. A session worktree keeps the layout of the commit it was made from, so
# after a move its path names an old folder, or nothing at all (#4303). The repository is matched by
# its GitHub name, never by a similar path. Returns 1 when no submodule of <repo> matches, and 2
# when more than one does.
current_submodule_path() {
  local repo=$1 slug record path found=""
  slug=$(submodule_slug "$2" "$3") || return 1
  while IFS= read -r record; do
    path=${record#* }
    [ "$(submodule_slug "$repo" "$path")" = "$slug" ] || continue
    [ -z "$found" ] || return 2
    found=$path
  done < <(git config -f "$repo/.gitmodules" --get-regexp '^submodule\..*\.path$' 2>/dev/null)
  case "/$found/" in // | */../* | */./*) return 1 ;; esac
  printf '%s\n' "$found"
}

# repository_origin <git-dir> — print the repository's origin. Every URL of one GitHub repository
# reads the same; any other origin is printed as it is, since /mirror/sub and /mirror/sub.git can
# be two repositories. Reads only the repository's own file, so a machine-wide setting never
# stands in for a missing origin. Fails when it names none, and for a linked worktree, whose
# shared repository may lie anywhere.
repository_origin() {
  local url
  url=$(git config --file "$1/config" --get remote.origin.url 2>/dev/null) || return 1
  [ -n "$url" ] || return 1
  github_slug "$url" || printf '%s\n' "$url"
}

# handoff_reaped_refs <repo> <session worktree> <nested submodule> — copy the nested
# repository's refs/reaped/* into the same submodule's repository in <repo>'s own checkout,
# and verify every one arrived.
#
# The per-repo sweep writes refs/reaped/<sha> before each removal, so a reaped commit stays
# restorable after a stale remote-tracking ref is pruned. A nested pass writes them into the
# session worktree's own submodule repository, under the session's admin directory, which
# the root sweep deletes with the parent. Copied here they outlive it. Returns 1, with the
# reason in HANDOFF_NOTE, whenever that cannot be done and verified; the caller then keeps
# the parent. The emptied nested repository is rechecked on every run, so a later run
# completes the handoff once the checkout's copy of the submodule is populated.
HANDOFF_NOTE=""
handoff_reaped_refs() {
  local repo=$1 wt_real=$2 sub_real=$3 sub_gitdir wt_gitdir refs rel moved moved_rc
  local durable durable_real durable_gitdir ref sha origin
  sub_gitdir=$(git -C "$sub_real" rev-parse --absolute-git-dir 2>/dev/null) || {
    HANDOFF_NOTE="cannot resolve the nested repository"
    return 1
  }
  refs=$(git --git-dir="$sub_gitdir" for-each-ref --format='%(refname) %(objectname)' \
    refs/reaped/ 2>/dev/null) || {
    HANDOFF_NOTE="cannot list its refs/reaped"
    return 1
  }
  [ -n "$refs" ] || return 0
  wt_gitdir=$(git -C "$wt_real" rev-parse --absolute-git-dir 2>/dev/null) || {
    HANDOFF_NOTE="cannot resolve the session's admin directory"
    return 1
  }
  case "$sub_gitdir" in
  "$wt_gitdir"/?*) ;;
  *) return 0 ;; # not under the parent's admin directory, so it outlives the parent
  esac
  rel=${sub_real#"$wt_real"/}
  moved=$(current_submodule_path "$repo" "$wt_real" "$rel")
  moved_rc=$?
  if [ "$moved_rc" -eq 2 ]; then
    HANDOFF_NOTE="more than one submodule of ${repo#"$ROOT"/} is the repository of $rel"
    return 1
  fi
  # With no match the old path is tried. Either way the origin check below decides.
  [ "$moved_rc" -ne 0 ] || rel=$moved
  durable="$repo/$rel"
  if [ -L "$durable" ] || [ ! -d "$durable" ]; then
    HANDOFF_NOTE="$rel is not populated in ${repo#"$ROOT"/}; remedy: .claude/scripts/submodule-init.sh"
    return 1
  fi
  durable_real=$(cd "$durable" 2>/dev/null && pwd -P) || {
    HANDOFF_NOTE="cannot resolve $durable"
    return 1
  }
  if [ "$(git -C "$durable_real" rev-parse --show-toplevel 2>/dev/null)" != "$durable_real" ]; then
    HANDOFF_NOTE="$rel is not a repository of its own in ${repo#"$ROOT"/}"
    return 1
  fi
  durable_gitdir=$(git -C "$durable_real" rev-parse --absolute-git-dir 2>/dev/null) || {
    HANDOFF_NOTE="cannot resolve the repository of $durable_real"
    return 1
  }
  case "$durable_gitdir" in
  "$wt_gitdir" | "$wt_gitdir"/*)
    HANDOFF_NOTE="its only copy is inside the session"
    return 1
    ;;
  esac
  # A folder at the right path can still hold another repository, such as a leftover from an
  # earlier layout. The refs would be out of reach there once the parent is gone.
  origin=$(repository_origin "$sub_gitdir") &&
    [ "$(repository_origin "$durable_gitdir")" = "$origin" ] || {
    HANDOFF_NOTE="$rel in ${repo#"$ROOT"/} does not have the same origin"
    return 1
  }
  git --git-dir="$durable_gitdir" fetch --quiet --no-tags --no-write-fetch-head \
    "$sub_gitdir" 'refs/reaped/*:refs/reaped/*' 2>/dev/null || {
    HANDOFF_NOTE="could not copy refs/reaped into $durable_real"
    return 1
  }
  while read -r ref sha; do
    [ "$(git --git-dir="$durable_gitdir" rev-parse -q --verify "$ref^{commit}" 2>/dev/null)" = "$sha" ] || {
      HANDOFF_NOTE="$ref did not arrive in $durable_real"
      return 1
    }
  done <<<"$refs"
}

# sweep_nested_submodule_worktrees <repo> [session_root] — sweep the worktrees nested in the
# initialised submodules of each of <repo>'s session worktrees under [session_root] (default
# <repo>/.claude/worktrees), BEFORE <repo> itself is swept in that root (#3673).
#
# A run inside a session worktree can populate a submodule there and add a linked worktree
# of that submodule's repository under <session>/<sub>/.claude/worktrees/. That repository
# lives in the session worktree's own admin directory, so no other sweep ever visits it, and
# the repo's own sweep rightly keeps the parent: the nested worktree would die with it. The
# parent was therefore kept forever (about 20 of 84 kept worktrees on 2026-09-29). Reaping
# the nested one first lets the same run's sweep reconsider the parent. The nested root is
# .claude/worktrees in a Codex session too: the per-run worktree helper resolves the mandated
# `.claude/worktrees/maint-<runid>` from the submodule, whichever lane runs it (#3713).
#
# Salvage is OFF for these passes. Its refs would be written into the session worktree's own
# submodule repository, which is deleted with the parent, so it would promise preservation it
# cannot deliver. Only a nested worktree with nothing to lose is reaped; every other per-repo
# KEEP rule applies unchanged. A session worktree a live process works in is left whole, the
# same protection the repo's own sweep gives it. Every failure here is confined to one session
# worktree, so it is recorded (nested_failed) rather than aborting the run.
sweep_nested_submodule_worktrees() {
  local repo=$1 session_root=${2:-$1/.claude/worktrees} session_real wts wt wt_real
  local subs sub sub_real sub_wts
  [ -d "$session_root" ] || return 0
  session_real=$(cd "$session_root" 2>/dev/null && pwd -P) || {
    nested_failed "cannot resolve $session_root"
    return 0
  }
  wts=$(git -C "$repo" worktree list --porcelain 2>/dev/null) || {
    nested_failed "cannot list the worktrees of $repo"
    return 0
  }
  while IFS= read -r wt; do
    [ -n "$wt" ] || continue
    # A registration whose directory is gone has nothing nested to sweep.
    [ -d "$wt" ] || continue
    wt_real=$(cd "$wt" 2>/dev/null && pwd -P) || {
      nested_failed "cannot resolve $wt"
      continue
    }
    case "$wt_real" in
    "$session_real"/?*) ;;
    *) continue ;; # the main checkout, or a worktree outside the session root
    esac
    nested_live_cwds || {
      retain_parent "$wt_real"
      nested_failed "cannot read live process CWDs (lsof) for $wt_real"
      continue
    }
    if nested_session_is_live "$wt_real"; then
      printf '\n### SKIP %s (a live process works inside it — its nested worktrees are left alone)\n' \
        "${wt_real#"$ROOT"/}"
      continue
    fi
    # Scope each child from parent metadata before entering its checkout.
    ELIGIBLE=""
    if ! eligible_submodules "$wt_real" 1; then
      printf '\n### SKIP %s (cannot list its submodules)\n' "${wt_real#"$ROOT"/}"
      retain_parent "$wt_real"
      nested_failed "cannot list the submodules of ${wt_real#"$ROOT"/}"
      continue
    fi
    subs=$ELIGIBLE
    while IFS= read -r sub; do
      [ -n "$sub" ] || continue
      [ -d "$sub/.claude/worktrees" ] || continue
      if [ -L "$sub" ]; then
        printf '\n### SKIP %s (submodule path is a symlink — refusing to follow it)\n' "${sub#"$ROOT"/}"
        continue
      fi
      sub_real=$(cd "$sub" 2>/dev/null && pwd -P) || {
        retain_parent "$wt_real"
        nested_failed "cannot resolve $sub"
        continue
      }
      case "$sub_real" in
      "$wt_real"/?*) ;;
      *)
        printf '\n### SKIP %s (escapes its session worktree: %s)\n' "${sub#"$ROOT"/}" "$sub_real"
        continue
        ;;
      esac
      # An aliased child can enumerate another repository before sweep() gets
      # its chance to refuse it. Keep the parent until its recovery refs can
      # be inspected and handed off through the child's own repository.
      repository_sweep_ready "$sub_real" continue || {
        retain_parent "$wt_real"
        continue
      }
      # Sweep only a repository that has a linked worktree to sweep. The emptied
      # .claude/worktrees stays behind after a reap, and would otherwise cost a full per-repo
      # pass (lsof, worktree list) on every later run.
      sub_wts=$(git -C "$sub_real" worktree list --porcelain 2>/dev/null) || {
        retain_parent "$wt_real"
        nested_failed "cannot list the worktrees of ${sub_real#"$ROOT"/}"
        continue
      }
      if [ "$(grep -c '^worktree ' <<<"$sub_wts")" -gt 1 ]; then
        # Recheck after submodule enumeration: a process may have entered the
        # parent since the earlier check, and this call is about to delete below it.
        nested_live_cwds || {
          retain_parent "$wt_real"
          nested_failed "cannot refresh live process CWDs (lsof) for $wt_real"
          break
        }
        if nested_session_is_live "$wt_real"; then
          printf '\n### SKIP %s (a live process works inside it — its nested worktrees are left alone)\n' \
            "${wt_real#"$ROOT"/}"
          break
        fi
        # A claimed parent is owned even with no process inside it. The repo's sweep keeps
        # it, but only after this pass would already have removed the worktree below it.
        # Check here, immediately before deleting, and treat a malformed marker as a claim.
        ownership_claim_state "$wt_real"
        case $? in
        0)
          printf '\n### SKIP %s (active ownership claim: %s — its nested worktrees are left alone)\n' \
            "${wt_real#"$ROOT"/}" "$CLAIM_DETAIL"
          break
          ;;
        2)
          printf '\n### SKIP %s (ambiguous ownership claim: %s — its nested worktrees are left alone)\n' \
            "${wt_real#"$ROOT"/}" "$CLAIM_DETAIL"
          break
          ;;
        esac
        sweep "$sub_real" "" 0 continue
      fi
      # Runs whether or not this run reaped anything here: refs left by an earlier run whose
      # handoff failed are handed off as soon as it can succeed. dry-run writes nothing.
      if [ "$MODE" = apply ] && ! handoff_reaped_refs "$repo" "$wt_real" "$sub_real"; then
        printf '\n### RETAIN %s (%s: %s — its reaped commits'"'"' recovery refs would die with it)\n' \
          "${wt_real#"$ROOT"/}" "${sub_real#"$wt_real"/}" "$HANDOFF_NOTE"
        retain_parent "$wt_real"
        nested_failed "could not hand off the recovery refs of ${sub_real#"$ROOT"/}"
      fi
    done <<<"$subs"
  done <<<"$(printf '%s\n' "$wts" | awk '/^worktree /{print substr($0,10)}')"
}

# sweep_root <repo_path> [worktree_root, empty = <repo_path>/.claude/worktrees] — first the
# worktrees nested in the submodules of that root's session worktrees, which only this lane's
# sweep can reach (#3673, #3713), then the root itself, which can then reconsider the parents.
sweep_root() {
  repository_sweep_ready "$1" || return 0
  sweep_nested_submodule_worktrees "$1" "${2:-}"
  sweep "$1" "${2:-}"
}

# has_worktree_under <repo_path> <root> — 0 when the repository registers a worktree inside
# <root>, or its list cannot be read (the sweep then reports that failure itself); 1 when it
# provably registers none there.
has_worktree_under() {
  local list root_real p p_real
  [ -d "$2" ] || return 1
  root_real=$(cd "$2" 2>/dev/null && pwd -P) || return 0
  list=$(git -C "$1" worktree list --porcelain 2>/dev/null) || return 0
  while IFS= read -r p; do
    case "$p" in worktree\ *) p=${p#worktree } ;; *) continue ;; esac
    p_real=$(cd "$p" 2>/dev/null && pwd -P) || p_real=$p
    case "$p_real" in "$root_real"/?*) return 0 ;; esac
  done <<<"$list"
  return 1
}

# sweep_lane <repo_path> — every worktree root the selected lane owns, for that repository's
# registrations, and no other root. Codex runs also keep a submodule's worktrees in the
# MONOREPO's .codex/worktrees (measured on the reference host), so each submodule is swept
# there too; the Codex app's worktree dir holds monorepo worktrees only.
# Claude runs do the same in the MONOREPO's .claude/worktrees (#4922): the root pass can only
# call such a folder "not a registered worktree", because it is the submodule's worktree, so
# the submodule's own pass judges it with every gate. That pass also keeps any worktree whose
# branch is outside claude/, so a folder another lane put there is left for that lane. It runs
# only when the submodule registers a worktree there, so the output gains no line otherwise.
BRANCH_NAMESPACE=""
sweep_lane() {
  case "$LANE" in
  claude)
    sweep_root "$1"
    if [ "$1" != "$ROOT" ] && has_worktree_under "$1" "$ROOT/.claude/worktrees"; then
      BRANCH_NAMESPACE=claude
      sweep_root "$1" "$ROOT/.claude/worktrees"
      BRANCH_NAMESPACE=""
    fi
    ;;
  codex)
    sweep_root "$1" "$1/.codex/worktrees"
    if [ "$1" = "$ROOT" ]; then
      sweep_root "$1" "$CODEX_APP_ROOT"
    else sweep_root "$1" "$ROOT/.codex/worktrees"; fi
    ;;
  esac
}

sweep_lane "$ROOT"

# Scope every child before checking its checkout or invoking the per-repository sweep.
ELIGIBLE=""
if ! eligible_submodules "$ROOT" 0; then
  printf "worktree-cleanup-all: ABORTING — submodule eligibility is unknown\n" >&2
  exit 2
fi
submodules=$ELIGIBLE
if [ -n "$submodules" ]; then
  while IFS= read -r sub; do
    [ -n "$sub" ] || continue
    sub=${sub#"$ROOT"/}
    # .gitmodules is repository content, and the config parser happily accepts a path
    # like `../outside`. Concatenating that escapes ROOT, and if the resulting location
    # is another repository with .claude/worktrees the scheduled apply run would reap
    # worktrees outside the portfolio entirely. Resolve and require containment.
    # An absent path is an uninitialised submodule — nothing to sweep, skip quietly.
    # A path that EXISTS but cannot be resolved is an infrastructure failure (permissions,
    # a broken mount), and skipping it silently let the wrapper still print "done" and
    # exit 0 with that repository never swept.
    [ -e "$ROOT/$sub" ] || continue
    # A SYMLINK at the gitlink path resolves elsewhere: `pwd -P` would follow it to an
    # unrelated repository while the index query still validates the original lexical
    # path as a genuine gitlink, so the sweep would run against the link target.
    if [ -L "$ROOT/$sub" ]; then
      printf '\n### SKIP %s (gitlink path is a symlink — refusing to follow it)\n' "$sub"
      continue
    fi
    sub_real=$(cd "$ROOT/$sub" 2>/dev/null && pwd -P) || {
      printf 'worktree-cleanup-all: ABORTING — %s exists but cannot be resolved\n' "$sub" >&2
      exit 2
    }
    case "$sub_real" in
    "$ROOT"/?*) ;;
    *)
      printf '\n### SKIP %s (escapes the portfolio root: %s)\n' "$sub" "$sub_real"
      continue
      ;;
    esac
    # Containment is necessary but not sufficient: a stale or malformed .gitmodules entry
    # can name an ordinary nested repository inside ROOT, which is not a portfolio
    # submodule and must not be swept. Require the path to be a real gitlink (mode
    # 160000) in the parent's index.
    # The query's status is captured separately: an unreadable or corrupt index makes the
    # substitution empty, which would read as "not a gitlink" and silently skip a real
    # submodule while the run still reported success.
    # `:(literal)` because a pathspec is a GLOB by default: a .gitmodules path containing
    # pathspec metacharacters would otherwise validate a DIFFERENT index entry — `mods/[ab]`
    # matches a real `mods/a` gitlink — so the check would pass on one path while apply mode
    # swept the ordinary nested repository at the literal path.
    stage=$(git -C "$ROOT" ls-files --stage -- ":(literal)$sub" 2>/dev/null)
    stage_rc=$?
    if [ "$stage_rc" -ne 0 ]; then
      printf 'worktree-cleanup-all: ABORTING — cannot read the index to validate %s\n' "$sub" >&2
      exit 2
    fi
    # Exactly one entry, whose RECORDED path is exactly $sub, and it is a gitlink. The literal
    # pathspec above already prevents the glob match; comparing the returned pathname is the
    # belt-and-braces half, and it also rejects the multi-line result a future pathspec change
    # could reintroduce — `cut -c1-6` reads only the first line, so two entries would be judged
    # by whichever sorted first.
    if [ "$(printf '%s\n' "$stage" | grep -c .)" -ne 1 ] ||
      [ "$(printf '%s' "$stage" | cut -f2-)" != "$sub" ] ||
      [ "$(printf '%s' "$stage" | cut -c1-6)" != "160000" ]; then
      printf '\n### SKIP %s (not a gitlink in the index — not a portfolio submodule)\n' "$sub"
      continue
    fi
    sweep_lane "$sub_real"
  done <<<"$submodules"
fi

# ---------------------------------------------------------------------------
# Leaked claim tips (monorepo#3590). The claim protocol retires an `agent-claim/<issue>` tip when
# its draft PR opens, but a run that dies first leaves the tip behind, and nothing removed those
# but a person running agent-claim-sweep.sh by hand (88 across the portfolio on 2026-09-25). So the
# claude lane runs that sweep here, after every worktree root above was swept, for each repository
# in the Portfolio map.
#
#   - It runs last, so a failed or UNKNOWN claim sweep can never stop a worktree sweep. It is
#     still visible: its lines are printed, and it makes this script exit 2 once it has finished.
#   - Each run's pre-flight also calls this script, so it runs at most once every
#     WORKTREE_CLEANUP_CLAIM_SWEEP_MIN_HOURS (default 20) per mode. That keeps it daily under the
#     6-hourly scheduled sweep, about one issue read per tip. Only a run that read every repository
#     and every tip cleanly restarts the clock. An incomplete one is retried, but not before
#     WORKTREE_CLEANUP_CLAIM_SWEEP_RETRY_HOURS (default 3), so a tip that can never be judged costs
#     one attempt every few hours, not every run's API reads; the runs in between read nothing
#     and still exit 2. Git and gh never prompt.
#   - agent-claim-sweep.sh needs no clone: an empty repository whose `origin` names the GitHub
#     repository is enough. dry-run here passes dry-run there; only apply deletes, and only tips
#     whose issue reads closed, by compare-and-swap.
#   - WORKTREE_CLEANUP_CLAIM_SWEEP=off skips it; any other value names the per-repository sweep to
#     run instead of agent-claim-sweep.sh, which is how the tests run it without the network.
CLAIM_SWEEP_FAILED=0
claim_sweep_portfolio() {
  local sweep=${WORKTREE_CLEANUP_CLAIM_SWEEP:-$SCRIPT_DIR/agent-claim-sweep.sh}
  local min_hours=${WORKTREE_CLEANUP_CLAIM_SWEEP_MIN_HOURS:-20}
  local retry_hours=${WORKTREE_CLEANUP_CLAIM_SWEEP_RETRY_HOURS:-3}
  local stamp="$HOME/.claude/agent-claim-sweep-$MODE.last" now last repo dir out rc summary
  local attempt="$HOME/.claude/agent-claim-sweep-$MODE.attempt" tried
  local repos=0 kept=0 removed=0 raced=0 failed=0 unknown=0 field value
  printf '\n### claim tips (agent-claim/*) across the Portfolio map\n'
  if [ "$sweep" = off ]; then
    printf 'claims skipped: WORKTREE_CLEANUP_CLAIM_SWEEP=off\n'
    return 0
  fi
  case "$min_hours:$retry_hours" in
  *[!0-9:]* | :* | *:)
    printf 'claims UNKNOWN: the claim-sweep intervals are not whole numbers of hours: %s\n' "$min_hours:$retry_hours"
    return 2
    ;;
  esac
  [ -x "$sweep" ] || {
    printf 'claims UNKNOWN: the claim sweep %s is not executable\n' "$sweep"
    return 2
  }
  now=$(date +%s 2>/dev/null) || now=''
  case "$now" in '' | *[!0-9]*)
    printf 'claims UNKNOWN: cannot read the clock\n'
    return 2
    ;;
  esac
  if [ -f "$stamp" ]; then
    last=$(cat "$stamp" 2>/dev/null) || last=''
    case "$last" in
    '' | *[!0-9]*) ;; # An unreadable stamp sweeps again; it never skips.
    *)
      if [ $((now - last)) -lt $((min_hours * 3600)) ] && [ $((now - last)) -ge 0 ]; then
        printf 'claims skipped: last complete %s sweep %sh ago (minimum %sh)\n' \
          "$MODE" "$(((now - last) / 3600))" "$min_hours"
        return 0
      fi
      ;;
    esac
  fi
  # A failed attempt waits out its retry interval, reading nothing and still failing, so the
  # lane sweep keeps reporting it until a sweep is clean. Only an attempt that did not finish
  # cleanly leaves this stamp, and a clean one removes it.
  if [ -f "$attempt" ]; then
    tried=$(cat "$attempt" 2>/dev/null) || tried=''
    case "$tried" in
    '' | *[!0-9]*) ;;
    *)
      if [ $((now - tried)) -lt $((retry_hours * 3600)) ] && [ $((now - tried)) -ge 0 ]; then
        printf 'claims skipped: the last %s attempt %sh ago did not finish cleanly; retrying after %sh\n' \
          "$MODE" "$(((now - tried) / 3600))" "$retry_hours"
        # Nothing is read, but the last result was not clean, and it still is not.
        return 2
      fi
      ;;
    esac
  fi
  mkdir -p "$HOME/.claude" 2>/dev/null && printf '%s\n' "$now" >"$attempt" 2>/dev/null ||
    printf 'claims: could not record the attempt time in %s\n' "$attempt"
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    repos=$((repos + 1))
    if ! dir=$(mktemp -d 2>/dev/null) || ! git init -q "$dir" 2>/dev/null ||
      ! git -C "$dir" remote add origin "https://github.com/devantler-tech/$repo.git" 2>/dev/null; then
      printf 'UNKNOWN devantler-tech/%s could not prepare an empty repository\n' "$repo"
      unknown=$((unknown + 1))
      [ -z "${dir:-}" ] || rm -rf "$dir"
      continue
    fi
    # A scheduled sweep has no terminal: git and gh must fail rather than wait for input, and a
    # transfer stalled below 1 KB/s for a minute is abandoned.
    if [ "$MODE" = apply ]; then
      out=$(GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1 GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60 \
        "$sweep" --repo "devantler-tech/$repo" --repo-dir "$dir" --apply 2>&1)
      rc=$?
    else
      out=$(GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1 GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60 \
        "$sweep" --repo "devantler-tech/$repo" --repo-dir "$dir" 2>&1)
      rc=$?
    fi
    rm -rf "$dir"
    # Every tip that moves or cannot be judged is printed; tips kept on open issues are counted.
    [ -z "$out" ] || printf '%s\n' "$out" | grep -v '^KEEP ' || true
    summary=$(printf '%s\n' "$out" | grep '^agent-claim-sweep: repo=' | tail -n 1)
    if [ -z "$summary" ]; then
      printf 'UNKNOWN devantler-tech/%s the sweep printed no summary (exit %s)\n' "$repo" "$rc"
      unknown=$((unknown + 1))
      continue
    fi
    for field in kept removed raced failed unknown; do
      value=$(printf '%s\n' "$summary" | sed -n "s/.* $field=\([0-9][0-9]*\).*/\1/p")
      case "$value" in '' | *[!0-9]*)
        value=1
        field=unknown
        ;;
      esac
      case "$field" in
      kept) kept=$((kept + value)) ;;
      removed) removed=$((removed + value)) ;;
      raced) raced=$((raced + value)) ;;
      failed) failed=$((failed + value)) ;;
      unknown) unknown=$((unknown + value)) ;;
      esac
    done
    # A nonzero exit the summary does not explain is still not a clean sweep.
    if [ "$rc" -ne 0 ] && ! grep -Eq ' (raced|failed|unknown)=[1-9]' <<<"$summary"; then
      unknown=$((unknown + 1))
    fi
  done <<<"$PORTFOLIO_REPOS"
  [ "$MODE" = apply ] || printf '(dry-run: removed counts tips that WOULD be removed)\n'
  printf 'claims mode=%s repos=%s kept=%s removed=%s raced=%s failed=%s unknown=%s\n' \
    "$MODE" "$repos" "$kept" "$removed" "$raced" "$failed" "$unknown"
  if [ "$unknown" -ne 0 ] || [ "$failed" -ne 0 ] || [ "$raced" -ne 0 ] || [ "$repos" -eq 0 ]; then
    return 2
  fi
  mkdir -p "$HOME/.claude" 2>/dev/null && printf '%s\n' "$now" >"$stamp" 2>/dev/null ||
    printf 'claims: could not record the sweep time in %s; the next run sweeps again\n' "$stamp"
  rm -f "$attempt"
  return 0
}
if [ "$LANE" = claude ]; then
  claim_sweep_portfolio || CLAIM_SWEEP_FAILED=2
fi

printf '\n=== done (manifests in %s) ===\n' "$MANIFEST_DIR"
if [ "$CLAIM_SWEEP_FAILED" -ne 0 ]; then
  printf 'worktree-cleanup-all: the claim-tip sweep did not finish cleanly — see the claims lines above\n' >&2
fi
if [ "$NESTED_FAILED" -ne 0 ]; then
  printf 'worktree-cleanup-all: a sweep failed or kept worktrees it could not judge — see above\n' >&2
  exit "$NESTED_FAILED"
fi
[ "$CLAIM_SWEEP_FAILED" -eq 0 ] || exit "$CLAIM_SWEEP_FAILED"
