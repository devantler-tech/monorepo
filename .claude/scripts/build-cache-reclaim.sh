#!/usr/bin/env bash
# Reclaim agent-generated build caches and per-run temp trees.
#
# Why this exists: three agent lanes build and test Go continuously, and every run
# writes the shared Go build cache and often a dedicated per-run GOCACHE/GOPATH under
# the system temp directory. Nothing reaped any of it, and the host filled to 100%
# (monorepo#3253) with 55 GB of build cache and ~64 GB of per-run trees. Go's own
# trimming only evicts entries unused for ~5 days, and with hourly lanes touching the
# same packages those entries never go cold.
#
# On 2026-09-29 the host reached 99% again (monorepo#3675) from two consumers this sweep
# could not see: 15.7 GB of Go's own orphaned work dirs, left in the per-user temp dir by
# go commands that were killed, and a 3.3 GB golangci-lint cache that nothing budgeted.
#
# This is the sibling of worktree-cleanup-all.sh, which reaps abandoned worktrees. That
# one covers ~4% of the agent's disk churn; this covers the rest.
#
# Usage:
#   build-cache-reclaim.sh [--cache-only] [dry-run|apply] [min_age_days] [cache_budget_gb]
#
# Defaults: dry-run, 3 days, 10 GB.
# --cache-only selects recognized regenerable caches (1, 2b, 2c, 3, 3a). It excludes
# run data, loose files, work dirs, profiles, images, transcripts and worktree retention.
# Low-disk cache recovery names this scope explicitly (#4517); the broader interface
# retains its existing approved retention policy and safety checks.
#
# Exit: 0 every sweep read its input; 2 a usage or setting error, or a scan that could not be
# read (logged as UNKNOWN -- the summary is then partial, never clean).
#
# What it covers, in the order it runs:
#   1. GOCACHE and GOMODCACHE, each cleaned only when it exceeds cache_budget_gb.
#   2. Per-run trees under the temp root: every directory there this user owns, whatever
#      it is named, once nothing in it was written for a threshold counted in HOURS
#      (2026-10-12: 14 GB of one-to-three-day-old trees, half under names no prefix list
#      knew, monorepo#4136). A short keep-list names what is never considered.
#   2a. Loose plain files directly under the temp root -- built binaries, tarballs, captures --
#      by the same owner, name, keep-list and idle rules, from a minimum size (monorepo#4311).
#   2b. Per-run Go and golangci-lint caches directly under the temp root, one level below
#      a Claude Code session scratchpad (claude-*/<project>/<session>/scratchpad/<cache>), or
#      one level below a Codex app task directory (<CODEX_HOME>/worktrees/<id>/<cache>, where a
#      worktree is never a candidate and one whose git registration is gone is only reported,
#      monorepo#4248), whatever they are named, recognised by the README each tool writes
#      into its cache and reclaimed once nothing was written to them for a threshold counted in HOURS
#      (2026-09-30: 75 GB). A Go build cache a lane REUSES is never idle, so while it is still
#      being written to it is emptied only when it exceeds cache_budget_gb (monorepo#3831).
#   2d. Finished Claude Code sessions' folders (claude-*/<project>/<session>) under the temp
#      root, by the per-run tree rules; the claude-* root and its project folders are kept
#      (2026-11-13: 6.7 GB in 169 idle folders, monorepo#5018).
#   2c. Per-lane fallback module caches (go-mod-*) directly under the temp root, each removed
#      only when it exceeds cache_budget_gb.
#   3. The golangci-lint cache, emptied only when it exceeds its own, smaller budget.
#   3a. npm's regenerable _cacache, under its own budget (monorepo#4487). npm's
#       installed npx tools, logs, credentials and dependency trees are never candidates.
#   4. Go's orphaned work dirs (go-build<digits>, go-link-<digits>) directly under the
#      per-user temp dir and under the temp root (a lane may run with TMPDIR set to either),
#      and under GOTMPDIR when the go command has one,
#      older than a threshold counted in HOURS.
#   4b. Abandoned browser test profiles (rod/user-data/<16 hex digits>) under that same
#      temp dir, older than a threshold counted in HOURS (2026-10-06: 30 GB, monorepo#3883).
#   5. The local container runtime's image store, when the `container` CLI is installed:
#      images no container uses, unpacked longer ago than a threshold counted in HOURS,
#      removed only while the store exceeds its own budget (2026-10-05: 57 GB unused,
#      monorepo#3848). Long-running containers are named in the output and never stopped.
#   5b. Codex's saved transcripts older than the retention the maintainer approved on
#      2026-10-15 and shortened to 7 days on 2026-10-19 (monorepo#4136, #4329), through
#      codex-transcript-retention.sh, which owns the rules.
#   5c. The Codex app's task worktrees nobody touched for 7 days, approved on 2026-10-19
#      (monorepo#4329), through codex-worktree-retention.sh, which owns the rules: in use,
#      uncommitted, unpushed or open-pull-request work is always kept. The Codex lane applies the
#      same rules itself at the end of every Codex turn, with a 24-hour window, and there also
#      archives folders that still hold work once 3 days idle (monorepo#2831); this 7-day pass,
#      which archives nothing, is the backstop for when that does not run.
#   5d. The Codex automations' per-run evidence folders older than 14 days that no open issue or
#      pull request links to, approved on 2026-11-25 (monorepo#5193, #5189), through
#      codex-evidence-retention.sh, which owns the rules.
#   6. A report, removing nothing: the free space the volume itself shows before and after,
#      and, while that is still below the low-space threshold, the largest entries under
#      the temp and cache dirs (monorepo#3883).
#
# Environment (all optional):
#   BUILD_CACHE_RECLAIM_TMPDIR                temp root for (2); default /private/tmp
#   BUILD_CACHE_RECLAIM_RUN_TREE_MIN_AGE_HOURS  idle threshold for (2); default 24, and
#                                             min_age_days * 24 when that is smaller
#   BUILD_CACHE_RECLAIM_RUN_TREE_KEEP         colon-separated name patterns (2) never
#                                             considers, added to the built-in keep-list
#   BUILD_CACHE_RECLAIM_LOOSE_FILE_MIN_MB     smallest loose file (2a) considers; default 10
#   BUILD_CACHE_RECLAIM_LOOSE_FILE_CTIME      `off` drops the change-time half of the idle rule
#                                             for (2a); test suite only, default on
#   BUILD_CACHE_RECLAIM_LINT_BUDGET_GB        budget for (3); default 2
#   BUILD_CACHE_RECLAIM_NPM_BUDGET_GB         budget for (3a); default 2
#   BUILD_CACHE_RECLAIM_NPM_CLI               npm executable for (3a), `off` skips; default npm
#   GOLANGCI_LINT_CACHE                       golangci-lint's own cache-dir override
#   BUILD_CACHE_RECLAIM_GO_TMPDIR             temp dir for (4); default `getconf
#                                             DARWIN_USER_TEMP_DIR`, else ${TMPDIR:-/tmp}
#   BUILD_CACHE_RECLAIM_GO_TMP_MIN_AGE_HOURS  age threshold for (4); default 6
#   BUILD_CACHE_RECLAIM_RUN_CACHE_IDLE_HOURS  idle threshold for (2b); default 6
#   BUILD_CACHE_RECLAIM_CODEX_WORKTREES       the Codex app worktree root (2b) also lists; default
#                                             ${CODEX_HOME:-~/.codex}/worktrees, `off` skips it
#   BUILD_CACHE_RECLAIM_CONTAINER_CLI         container runtime CLI for (5); default
#                                             `container`, `off` skips the step
#   BUILD_CACHE_RECLAIM_CONTAINER_STORE       that runtime's store directory; default
#                                             ~/Library/Application Support/com.apple.container
#   BUILD_CACHE_RECLAIM_CONTAINER_BUDGET_GB   image-store budget for (5); default 10
#   BUILD_CACHE_RECLAIM_CONTAINER_IMAGE_MIN_AGE_HOURS  age threshold for (5); default 24
#   BUILD_CACHE_RECLAIM_CONTAINER_LONG_RUN_HOURS       reporting threshold for (5); default 24
#   BUILD_CACHE_RECLAIM_BROWSER_PROFILE_MIN_AGE_HOURS  age threshold for (4b); default 6
#   BUILD_CACHE_RECLAIM_BROWSER_PROFILE_MAX   most profiles (4b) examines in one run; default
#                                             500, the rest are counted as deferred
#   BUILD_CACHE_RECLAIM_CODEX_TRANSCRIPTS     `off` skips (5b); default on
#   BUILD_CACHE_RECLAIM_CODEX_TRANSCRIPT_DAYS retention for (5b); default 7, at least 7
#   BUILD_CACHE_RECLAIM_CODEX_WORKTREES_RETENTION `off` skips (5c); default on
#   BUILD_CACHE_RECLAIM_CODEX_WORKTREE_DAYS   retention for (5c); default 7 (days, or hours as 24h); the
#                                             helper refuses under 24 hours
#   BUILD_CACHE_RECLAIM_CODEX_EVIDENCE_RETENTION `off` skips (5d); default on
#   BUILD_CACHE_RECLAIM_CODEX_EVIDENCE_DAYS   retention for (5d); default 14, at least 14
#   BUILD_CACHE_RECLAIM_LOW_FREE_GB           free space below which (6) names the largest
#                                             entries; default $DISK_PREFLIGHT_MIN_FREE_GB, else 20
#   BUILD_CACHE_RECLAIM_CONSUMER_ROOTS        colon-separated dirs (6) measures; default the
#                                             two temp dirs and the per-user cache dir, `off` skips
#   BUILD_CACHE_RECLAIM_CONSUMER_SCAN_SECONDS time (6) spends on each of them; default 20
#
# SAFETY — this deletes, so every rule below fails closed:
#   * Under the temp root only directories this user owns are considered, never a name on
#     the keep-list, a tree holding a mount point, or one with a socket, FIFO or device
#     inside (2), and only plain files this user owns with a single link, whose contents AND
#     inode are older than the threshold, and never a disk-image file (2a). Elsewhere only a
#     tree carrying a Go or golangci-lint cache README marker
#     (2b), named go-mod-* and laid out like a Go module cache (2c), or shaped exactly like
#     a Go work dir (4) or a browser test profile (4b) is.
#   * A tree younger than its age threshold is KEPT. The one exception is a marked Go build
#     cache over cache_budget_gb (2b), which is emptied while recent -- never while held open.
#   * A tree any running process holds open is KEPT, and each cache or tree is asked about
#     again immediately before it is removed.
#   * The caller's own session tree is KEPT.
#   * A Codex app worktree is KEPT, and so is everything below a task dir that is a checkout. One
#     whose git registration is gone is reported, never removed (2b).
#   * A Go work dir is KEPT while a Go toolchain process that could own it is running.
#     A go command accounted for by the work dir it runs a binary from owns no other dir.
#   * A browser test profile is KEPT while any process names it on its command line.
#   * The golangci-lint cache is KEPT while golangci-lint runs, and is emptied only when
#     it carries golangci-lint's own README marker.
#   * A container image is KEPT while any container, running or stopped, was created from
#     it, while it was unpacked within its age threshold, and whenever either cannot be told.
#     A container is never stopped or removed.
#   * Anything that cannot be positively classified is KEPT.
# The Go and golangci-lint caches are content-addressed and fully regenerable; removing
# them costs a rebuild, never data. A container image is the same kind of thing: removing
# one costs a pull, or a rebuild from its source when a lane built it locally.
set -uo pipefail

CACHE_ONLY=0
if [ "${1:-}" = --cache-only ]; then
  CACHE_ONLY=1
  shift
fi
MODE=${1:-dry-run}
MIN_AGE_DAYS=${2:-3}
CACHE_BUDGET_GB=${3:-10}

case "$MODE" in
  dry-run | apply) ;;
  *)
    printf 'build-cache-reclaim: mode must be dry-run or apply, got %s\n' "$MODE" >&2
    exit 2
    ;;
esac
case "$MIN_AGE_DAYS" in
  '' | *[!0-9]*)
    printf 'build-cache-reclaim: min_age_days must be a non-negative integer\n' >&2
    exit 2
    ;;
esac
# uint_setting validates one numeric setting and prints it as a decimal integer, or
# prints why not and returns 1. Every budget and threshold that reaches arithmetic goes
# through it.
#
# Bound the DIGITS before any arithmetic, then read them as decimal. Two distinct failures
# live here and a digits-only guard catches neither:
#   * a leading zero makes bash read the value as octal, so `08` is not mis-scaled -- it
#     is a hard parse error that aborts the GOCACHE branch, which is the reclaim that
#     actually recovers the space. `10#` forces base ten.
#   * a value beyond int64 wraps silently, and the `10#` conversion wraps with it, so the
#     bound has to be applied to the digit string rather than to the converted number.
#     Seven digits caps the budget near 9.5 PB, whose product with 1024 is nowhere near
#     the int64 limit. Unbounded, a wrapped negative budget makes every cache read as
#     over budget and be cleaned on every single sweep.
uint_setting() {
  local label=$1 value=$2
  case "$value" in
    '' | *[!0-9]*)
      printf 'build-cache-reclaim: %s must be a non-negative integer\n' "$label" >&2
      return 1
      ;;
  esac
  if [ "${#value}" -gt 7 ]; then
    printf 'build-cache-reclaim: %s is too large (max 7 digits)\n' "$label" >&2
    return 1
  fi
  printf '%s' "$((10#$value))"
}

CACHE_BUDGET_GB=$(uint_setting cache_budget_gb "$CACHE_BUDGET_GB") || exit 2
# The golangci-lint cache gets its OWN budget rather than cache_budget_gb. That argument is
# sized for the Go build cache, the largest and most valuable cache here; at 10 GB it
# would never have touched the 3.3 GB lint cache measured when the host filled, so the
# gap would have stayed open. A lint cache is cheap to rebuild, so it is held smaller.
LINT_BUDGET_GB=$(uint_setting BUILD_CACHE_RECLAIM_LINT_BUDGET_GB \
  "${BUILD_CACHE_RECLAIM_LINT_BUDGET_GB:-2}") || exit 2
NPM_BUDGET_GB=$(uint_setting BUILD_CACHE_RECLAIM_NPM_BUDGET_GB \
  "${BUILD_CACHE_RECLAIM_NPM_BUDGET_GB:-2}") || exit 2
# Go's work dirs are aged in HOURS, not min_age_days. A go command's work dir is live only
# while that command runs, and every holder check below still applies, so waiting three
# days only lets orphans pile up: 15.7 GB of them were 0-2 days old when the host filled.
GO_TMP_MIN_AGE_HOURS=$(uint_setting BUILD_CACHE_RECLAIM_GO_TMP_MIN_AGE_HOURS \
  "${BUILD_CACHE_RECLAIM_GO_TMP_MIN_AGE_HOURS:-6}") || exit 2
# A per-run build cache under the temp root is idle once nothing has been WRITTEN to it for
# this many hours. Hours, not min_age_days, for the same reason: lanes create several a
# day at 6-12 GB each, and 75 GB of them filled the host before any reached four days.
RUN_CACHE_IDLE_HOURS=$(uint_setting BUILD_CACHE_RECLAIM_RUN_CACHE_IDLE_HOURS \
  "${BUILD_CACHE_RECLAIM_RUN_CACHE_IDLE_HOURS:-6}") || exit 2
# Per-run trees are aged in HOURS as well (monorepo#4136): the temp root turns over about
# 10 GB a day, so three whole days of it standing is more than the host's margin.
# min_age_days is still accepted, because the scheduled launcher passes it, but it can only
# SHORTEN this threshold: a caller asking for one day gets 24 hours, where `find -mtime +1`
# gave it two days.
MIN_AGE_DAYS=$(uint_setting min_age_days "$MIN_AGE_DAYS") || exit 2
RUN_TREE_MIN_AGE_HOURS=$(uint_setting BUILD_CACHE_RECLAIM_RUN_TREE_MIN_AGE_HOURS \
  "${BUILD_CACHE_RECLAIM_RUN_TREE_MIN_AGE_HOURS:-24}") || exit 2
if [ "$((MIN_AGE_DAYS * 24))" -lt "$RUN_TREE_MIN_AGE_HOURS" ]; then
  RUN_TREE_MIN_AGE_HOURS=$((MIN_AGE_DAYS * 24))
fi
# Loose files under the temp root (2a) share the per-run tree idle threshold. Below this size a
# file is never considered: the space is in binaries and tarballs, and a small file left at the
# top level is more likely a pid or state file some long-running tool reads by name.
LOOSE_FILE_MIN_MB=$(uint_setting BUILD_CACHE_RECLAIM_LOOSE_FILE_MIN_MB \
  "${BUILD_CACHE_RECLAIM_LOOSE_FILE_MIN_MB:-10}") || exit 2
# A loose file is idle only when BOTH its contents and its inode are old. Many tools set an old
# modification time on a file they have just created (tar x, cp -p, curl -R, mv of an old file),
# and a tree has its own directory's time to show that, but a lone file does not. Nothing can set
# a change time back, so it is the second signal. `off` exists only for the test suite, which
# cannot age a change time and checks this rule on its own case.
LOOSE_AGE_ARGS=(-mmin "+$((RUN_TREE_MIN_AGE_HOURS * 60))")
case "${BUILD_CACHE_RECLAIM_LOOSE_FILE_CTIME:-on}" in
  on) LOOSE_AGE_ARGS+=(-cmin "+$((RUN_TREE_MIN_AGE_HOURS * 60))") ;;
  off) ;;
  *)
    printf 'build-cache-reclaim: BUILD_CACHE_RECLAIM_LOOSE_FILE_CTIME must be on or off\n' >&2
    exit 2
    ;;
esac
# A browser test profile is live only while its browser runs, so it is aged in hours like a
# Go work dir. The per-run limit bounds the time one sweep spends on a large backlog.
BROWSER_PROFILE_MIN_AGE_HOURS=$(uint_setting BUILD_CACHE_RECLAIM_BROWSER_PROFILE_MIN_AGE_HOURS \
  "${BUILD_CACHE_RECLAIM_BROWSER_PROFILE_MIN_AGE_HOURS:-6}") || exit 2
BROWSER_PROFILE_MAX=$(uint_setting BUILD_CACHE_RECLAIM_BROWSER_PROFILE_MAX \
  "${BUILD_CACHE_RECLAIM_BROWSER_PROFILE_MAX:-500}") || exit 2
# Below this much free space after the sweep, the largest locations are named (6). The
# default follows the disk pre-flight's own threshold, so the two agree on what "low" is.
LOW_FREE_GB=$(uint_setting BUILD_CACHE_RECLAIM_LOW_FREE_GB \
  "${BUILD_CACHE_RECLAIM_LOW_FREE_GB:-${DISK_PREFLIGHT_MIN_FREE_GB:-20}}") || exit 2
CONSUMER_SCAN_SECONDS=$(uint_setting BUILD_CACHE_RECLAIM_CONSUMER_SCAN_SECONDS \
  "${BUILD_CACHE_RECLAIM_CONSUMER_SCAN_SECONDS:-20}") || exit 2

# The README each tool writes into every cache dir it opens, whenever it is missing. These
# are what prove a directory IS such a cache, whatever it is called (2b, 3).
GO_CACHE_MARKER='This directory holds cached build artifacts from the Go build system.'
LINT_CACHE_MARKER='This directory holds cached build artifacts from golangci-lint.'

TMPDIR_ROOT=${BUILD_CACHE_RECLAIM_TMPDIR:-/private/tmp}
# Claude Code's registry of running sessions, one <pid>.json per live process (2d).
CLAUDE_SESSIONS_DIR=${BUILD_CACHE_RECLAIM_CLAUDE_SESSIONS:-${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/sessions}

# resolve_go_tmpdir prints the directory the go command puts its work dirs in.
#
# The go command uses TMPDIR, and in a macOS session TMPDIR is the per-user dir under
# /var/folders, NOT /private/tmp -- which is why the per-run sweep never saw these dirs.
# `getconf` asks the OS for that dir rather than reading the environment, so a LaunchAgent
# started with launchd's minimal environment still finds the directory the lanes' go
# commands wrote into. Elsewhere getconf fails and TMPDIR decides, as it does for go.
resolve_go_tmpdir() {
  local dir
  if [ -n "${BUILD_CACHE_RECLAIM_GO_TMPDIR:-}" ]; then
    dir=$BUILD_CACHE_RECLAIM_GO_TMPDIR
  else
    dir=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) || dir=''
    [ -n "$dir" ] || dir=${TMPDIR:-/tmp}
  fi
  # getconf answers with a trailing slash; strip it so logged paths read cleanly.
  [ "$dir" = / ] || dir=${dir%/}
  printf '%s' "$dir"
}
GO_TMP_ROOT=$(resolve_go_tmpdir)

reclaimed_mb=0
kept=0
removed=0
# unknown counts scans that could not be read, so the summary and the exit status never call a
# partial pass clean.
unknown=0

log() { printf 'build-cache-reclaim: %s\n' "$*"; }
if [ "$CACHE_ONLY" -eq 1 ]; then
  log 'scope=cache-only — non-cache cleanup and retention passes disabled'
fi

# size_mb reports a directory's size, or the empty string when it cannot be measured.
# An unmeasurable tree is never removed: "I could not tell" must not become "delete".
size_mb() {
  local path=$1 out
  out=$(du -x -s -m "$path" 2>/dev/null | awk 'NR==1{print $1}') || return 1
  case "$out" in
    '' | *[!0-9]*) return 1 ;;
  esac
  printf '%s' "$out"
}

# free_kb prints the free space, in KB, on the volume the reclaimed space lives on, or
# returns 1 when it cannot be read. That volume is the one holding $HOME, not `/`: on macOS
# `/` is the sealed system volume, while the caches and temp dirs are on the data volume.
# -P keeps a long device name from wrapping the row, and the four numeric columns are read
# from the END of the row so a filesystem name holding spaces cannot shift them.
free_kb() {
  local out
  out=$(LC_ALL=C df -Pk -- "${HOME:-/}" 2>/dev/null |
    awk 'NR == 2 { for (i = NF; i > 3; i--) if ($i ~ /^[0-9]+%$/) { print $(i - 1); exit } }') || return 1
  case "$out" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "${#out}" -le 15 ] || return 1
  printf '%s' "$((10#$out))"
}
# Read before anything is removed, so the summary can report what the sweep freed from the
# volume's own reading. Folder sizes overstate it whenever files are shared between copies.
FREE_KB_BEFORE=$(free_kb) || FREE_KB_BEFORE=''

printf '\n===== %s  build-cache-reclaim (%s) =====\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$MODE"
log "temp root=${TMPDIR_ROOT} min_age_days=${MIN_AGE_DAYS} run_tree_min_age_hours=${RUN_TREE_MIN_AGE_HOURS} cache_budget_gb=${CACHE_BUDGET_GB}"
log "go temp dir=${GO_TMP_ROOT} go_tmp_min_age_hours=${GO_TMP_MIN_AGE_HOURS} lint_budget_gb=${LINT_BUDGET_GB}"

# ---------------------------------------------------------------------------
# 0. Liveness probe, shared by the cache gate below and the tree sweep further down.
#
# This sits ahead of BOTH consumers on purpose. `go clean -modcache` empties the whole
# module cache, so it needs the same "can I prove nothing is using this?" answer the tree
# sweep needs -- and it runs first, so the probe has to exist by then.
# ---------------------------------------------------------------------------
# find_lsof resolves an lsof binary. Its path differs by platform (/usr/sbin on macOS,
# /usr/bin on most Linux), and hardcoding one turns the liveness check into a permanent
# "everything is in use" on the other -- fail-closed, but a silent no-op that reclaims
# nothing forever. CI caught exactly that: every assertion failed on ubuntu while macOS
# passed. Resolve it, and if it genuinely does not exist say so loudly rather than
# reaping nothing in silence.
find_lsof() {
  local candidate
  candidate=$(command -v lsof 2>/dev/null) && [ -x "$candidate" ] && {
    printf '%s' "$candidate"
    return 0
  }
  for candidate in /usr/sbin/lsof /usr/bin/lsof /bin/lsof; do
    [ -x "$candidate" ] && {
      printf '%s' "$candidate"
      return 0
    }
  done
  return 1
}

LSOF_BIN=$(find_lsof) || LSOF_BIN=''
[ -n "$LSOF_BIN" ] ||
  log 'WARNING: no lsof found — cannot prove a tree is idle, so every tree will be KEPT'

# LSOF_SNAPSHOT holds every open path on this host, captured ONCE and then narrowed to
# the temp root. Probing per tree with `lsof +D` was measured at ~2 s on a 26k-file tree
# and a sweep can have hundreds of candidates, so a per-tree descent would cost many
# minutes; one system-wide pass costs ~7 s no matter how many trees there are.
#
# LSOF_OK is tracked separately from the snapshot's contents on purpose: an empty
# snapshot is a perfectly ordinary state (nothing open under the temp root), whereas a
# failed lsof must keep every tree. Collapsing the two would turn a probe failure into
# "nothing is in use" — a fail-open in a script that deletes.
LSOF_OK=0
LSOF_PATHS=''
LSOF_SNAPSHOT=''
if [ -n "$LSOF_BIN" ]; then
  if lsof_raw=$("$LSOF_BIN" -Fn 2>/dev/null) && [ -n "$lsof_raw" ]; then
    LSOF_OK=1
    # LSOF_PATHS keeps every open path on the host. The Go caches live OUTSIDE the temp
    # root, so the temp-root-narrowed snapshot below is the wrong instrument for them --
    # narrowing first and asking about a cache afterwards reports every cache as idle.
    LSOF_PATHS=$(printf "%s\n" "$lsof_raw" | sed -n "s/^n//p")
    # lsof reports PHYSICAL paths, so narrow on the resolved root. On macOS the usual
    # temp roots are symlinks (/tmp -> /private/tmp, /var -> /private/var); narrowing on
    # the caller-supplied spelling would discard every matching row and leave an empty
    # snapshot, so every tree would read as free. When the root cannot be resolved, keep
    # the whole snapshot rather than a wrong subset.
    lsof_root=$(cd -- "$TMPDIR_ROOT" 2>/dev/null && pwd -P) || lsof_root=""
    if [ -n "$lsof_root" ]; then
      LSOF_SNAPSHOT=$(printf "%s\n" "$LSOF_PATHS" | grep -F -- "$lsof_root" || true)
    else
      LSOF_SNAPSHOT=$LSOF_PATHS
    fi
    unset lsof_raw
  else
    log 'WARNING: lsof produced no usable snapshot — cannot prove a tree is idle, so every tree will be KEPT'
  fi
fi

# dir_in_use reports whether any process on this host holds a file at or below `dir`.
#
# It answers for a path that is NOT under the temp root, so it reads LSOF_PATHS rather
# than the narrowed snapshot. Same literal position-1 prefix test as holds_open, and for
# the same reason: a holder almost never has the top directory open, it holds something
# beneath it -- and a Go cache is exactly that shape, since every entry lands in a
# subdirectory. `index()` is literal, so a path containing regex metacharacters cannot
# make this match the wrong tree or nothing at all.
#
# Fail closed in every direction: no usable snapshot, or a path that cannot be resolved,
# reports "in use" so the caller keeps the cache. A cache kept costs one more sweep; a
# cache deleted under a running build costs that build its module files.
dir_in_use() {
  local dir=$1 canon
  [ "$LSOF_OK" -eq 1 ] || return 0
  canon=$(cd -- "$dir" 2>/dev/null && pwd -P) || return 0
  [ -n "$canon" ] || return 0
  # NO early `exit` in the match rule. Under `set -o pipefail`, an awk that exits on its
  # first hit closes the pipe, printf takes SIGPIPE, and the PIPELINE reports 141 -- which
  # this function reads as "not in use", and the caller then DELETES. Measured on a
  # ~20k-line snapshot: the early-exit form returns 141 on a genuine match, while the same
  # program over a short snapshot returns 0, so the bug only bites once the host is busy.
  # Scanning to EOF costs microseconds and is the only form whose status means what it says.
  printf "%s\n" "$LSOF_PATHS" |
    awk -v p="$canon" 'index($0, p "/") == 1 || $0 == p { found = 1 } END { exit !found }'
}

still_idle() {
  # Re-verify a single tree immediately before it is removed.
  #
  # It sits here, ahead of the cache gate, because every remover asks it: `go clean` on a Go
  # cache below, the golangci-lint cache, and the tree sweeps.
  #
  # The snapshot above is captured once, up front, and the loop then measures the size of
  # every candidate before it deletes any of them -- so minutes can pass between that
  # snapshot and a given unlink. A process that opens a file under a candidate inside that
  # window is simply not in the snapshot, and the tree is deleted while genuinely in use.
  # One targeted probe per tree costs time proportional to the DELETION set rather than to
  # the ~1600 candidates a sweep scans, which is why it is affordable here and was not
  # affordable as the primary check.
  #
  # This NARROWS the window; it does not close it, and nothing available here could. The
  # trees are created by agent harnesses this script does not own, so there is no lock to
  # take between the last observation and unlink(2). What remains is the gap between this
  # probe and the `rm` a few lines below, and the cost of losing that race is a rebuild of
  # regenerable content.
  #
  # `+D` descends the subtree, and its rows are judged rather than its exit status: it
  # exits 1 while PRINTING the processes that hold a tree, so an exit-status test calls a
  # tree free at the very moment lsof is naming who is using it.
  # Probe the RESOLVED path: lsof works in physical paths, so a symlinked spelling would
  # be asking about a different name for the same tree. A path that cannot be resolved is
  # reported in use, so it is kept.
  local path=$1 raw rc rows canon errfile diagnostics
  [ -n "$LSOF_BIN" ] || return 1
  canon=$(cd -- "$path" 2>/dev/null && pwd -P) || return 1
  [ -n "$canon" ] || return 1
  errfile=$(mktemp 2>/dev/null) || return 1
  # lsof's own status is kept apart from the row filter: inside a pipeline it would be lost.
  raw=$("$LSOF_BIN" +D "$canon" -Fn 2>"$errfile")
  rc=$?
  rows=$(printf '%s\n' "$raw" | sed -n 's/^n//p')
  diagnostics=$(cat -- "$errfile" 2>/dev/null)
  rm -f -- "$errfile"
  unset raw
  # A non-empty row set names a holder, so the tree is in use.
  [ -z "$rows" ] || return 1
  # lsof ends a scan with 0 or 1 whether or not it found a holder. Any other status -- a scan
  # killed part-way (a signal, a timeout) or one that could not start -- ended before it could
  # say, and its empty row set says nothing about the tree (monorepo#3819).
  case "$rc" in
    0 | 1) ;;
    *)
      unknown=$((unknown + 1))
      log "KEEP  (scan incomplete) $canon: lsof exited ${rc}"
      return 1
      ;;
  esac
  # An EMPTY row set is a claim about the SCAN, not about the tree, and on its own it is
  # not evidence of anything. Measured here: lsof exits 1 for an idle tree, for a tree
  # with a holder, and for a scan it could not finish alike, so the exit status separates
  # none of the three -- and a subdirectory it cannot opendir() yields exactly the same
  # empty row set as a genuinely idle tree. The diagnostic stream is the only signal that
  # tells those two apart, so an empty result counts as idle only when the scan ran clean.
  # Anything else keeps the tree: the same fail-closed direction as every other rule here,
  # and the cheap side of the trade -- a kept tree costs one more cycle, while a tree
  # deleted on an answer lsof never gave costs a live run its working state.
  # Both incomplete forms are counted UNKNOWN, so the run ends with exit 2 rather than a clean 0.
  if [ -n "$diagnostics" ]; then
    unknown=$((unknown + 1))
    log "KEEP  (scan incomplete) $canon: ${diagnostics%%$'\n'*}"
    return 1
  fi
  return 0
}

# PS_TABLE holds one "<elapsed-seconds> <name>" line per process on this host, captured
# ONCE. Open files alone cannot prove a Go work dir or the golangci-lint cache is idle: a
# running go command need not hold anything under its work dir between build steps, and
# golangci-lint opens cache entries only for the instant it reads or writes one. So both
# of those rules also ask which processes are running, and for how long.
#
# `comm` is read with -ww and cut to its last path component. macOS reports a full path
# and truncates it at the terminal width without -ww (measured here: a framework daemon's
# path ended in "Sup..."), and a truncated toolchain path would never match its name.
# Linux reports the bare name, so the cut is a no-op there.
#
# An elapsed time that does not parse is recorded as -1, which every reader treats as
# "cannot tell" -- never as young. PS_OK is tracked apart from the contents for the same
# reason LSOF_OK is: a failed ps must keep everything, not read as "nothing is running".
#
# PS_EPOCH is taken just BEFORE ps, so a process's age "now" is its elapsed time plus the
# seconds since PS_EPOCH -- an over-estimate by the ps call's own duration, which is the
# direction that keeps more, not less.
read_process_table() {
  local raw
  raw=$(ps -A -ww -o etime= -o comm= 2>/dev/null) || return 1
  [ -n "$raw" ] || return 1
  # etime is [[dd-]hh:]mm:ss on both BSD and procps ps.
  printf '%s\n' "$raw" | awk '
    {
      t = $1
      name = $0
      sub(/^[ \t]*[^ \t]+[ \t]*/, "", name)
      sub(/[ \t]+$/, "", name)
      sub(/.*\//, "", name)
      if (name == "") next
      d = 0
      if (t ~ /^[0-9]+-/) {
        d = substr(t, 1, index(t, "-") - 1)
        t = substr(t, index(t, "-") + 1)
      }
      secs = -1
      if (t ~ /^[0-9]+:[0-9]+:[0-9]+$/) {
        split(t, f, ":")
        secs = d * 86400 + f[1] * 3600 + f[2] * 60 + f[3]
      } else if (t ~ /^[0-9]+:[0-9]+$/) {
        split(t, f, ":")
        secs = d * 86400 + f[1] * 60 + f[2]
      }
      print secs, name
    }'
}

PS_OK=0
PS_TABLE=''
PS_EPOCH=$(date +%s 2>/dev/null) || PS_EPOCH=''
case "$PS_EPOCH" in
  '' | *[!0-9]*) PS_EPOCH='' ;;
esac
if [ -n "$PS_EPOCH" ] && PS_TABLE=$(read_process_table) && [ -n "$PS_TABLE" ]; then
  PS_OK=1
fi
[ "$PS_OK" -eq 1 ] ||
  log 'WARNING: ps produced no usable process table — every Go work dir and the golangci-lint cache will be KEPT'

# oldest_in_table prints the longest elapsed time, in seconds, of any process in table $1
# with one of the names that follow, or -1 when none of them is running. It returns 1 when
# that cannot be told: an empty table, or a matching process whose elapsed time did not
# parse. Callers read a 1 as "a holder may exist" and keep what they were asked about.
oldest_in_table() {
  local table=$1
  shift
  [ -n "$table" ] || return 1
  # Scans to EOF with no early `exit` in the rules, for the SIGPIPE reason documented on
  # dir_in_use: under pipefail an awk that quits early turns a real answer into a 141.
  printf '%s\n' "$table" | awk -v names="$*" '
    BEGIN { n = split(names, w, " "); for (i = 1; i <= n; i++) want[w[i]] = 1; max = -1 }
    {
      name = $0
      sub(/^[^ ]+ /, "", name)
      if (!(name in want)) next
      if ($1 < 0) bad = 1
      else if ($1 > max) max = $1
    }
    END { if (bad) exit 1; print max }'
}

# oldest_process_secs asks the same question of the up-front table.
oldest_process_secs() {
  [ "$PS_OK" -eq 1 ] || return 1
  oldest_in_table "$PS_TABLE" "$@"
}

# The toolchain processes that create or write into a Go work dir, or read a module cache. A
# killed go command's children can outlive it, so the tools are listed as well as the go
# command itself. Read by the fallback module-cache budget (2c) and the work-dir sweep (4).
GO_TOOLCHAIN_NAMES=(go compile link asm cgo vet)
# ---------------------------------------------------------------------------
# 1. Go build cache, trimmed only when it exceeds its budget.
#
# Unconditional cleaning would throw away a warm cache on every sweep and make each
# following build far slower for no space benefit, so the budget is what decides.
# ---------------------------------------------------------------------------
# find_go resolves a go binary. A LaunchAgent runs with launchd's minimal PATH
# (/usr/bin:/bin:/usr/sbin:/sbin), so a bare `command -v go` fails there and the Go
# cache -- the single largest consumer, and the whole reason this script exists -- would
# be silently skipped on every scheduled run while the script still exited 0. Verified
# live: the first scheduled run logged "go not on PATH".
find_go() {
  local candidate
  # BUILD_CACHE_RECLAIM_GO=none simulates a host with no go at all (the macOS CI runner is one), so
  # the no-go path is testable on a machine that has go in a fixed location.
  [ "${BUILD_CACHE_RECLAIM_GO:-}" != none ] || return 1
  candidate=$(command -v go 2>/dev/null) && [ -x "$candidate" ] && {
    printf '%s' "$candidate"
    return 0
  }
  for candidate in \
    /opt/homebrew/bin/go \
    /usr/local/go/bin/go \
    /usr/local/bin/go \
    "${HOME}/go/bin/go" \
    /opt/local/bin/go; do
    [ -x "$candidate" ] && {
      printf '%s' "$candidate"
      return 0
    }
  done
  return 1
}

# reclaim_go_cache trims ONE Go cache when it exceeds the budget, and keeps it otherwise.
#
# Both Go caches obey the same rule, so they share one implementation rather than two
# copies that can drift: an unconditional clean would throw away a warm cache on every
# sweep and make each following build far slower for no space benefit, so the budget is
# what decides. Every failure path KEEPS the cache -- an unmeasurable size and a failed
# clean are both "I could not tell", which must never become "delete".
#
# `go clean` is used rather than `rm -rf` deliberately: Go marks every file under the
# module cache read-only, so a plain recursive remove stops partway and leaves an
# orphaned remnant whose bumped mtime hides it from the age filter forever. `go clean`
# handles those permissions itself.
#
#   $1  label used in the log ("GOCACHE" / "GOMODCACHE")
#   $2  the `go env` variable naming the cache directory
#   $3  the `go clean` flag that empties it
reclaim_go_cache() {
  local label=$1 env_var=$2 clean_flag=$3
  local dir canon cache_mb budget_mb

  dir=$("$go_bin" env "$env_var" 2>/dev/null)
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  # Remembered by resolved path, so the fallback module-cache sweep (2c) does not decide, or
  # count, the same cache a second time when GOMODCACHE names one of its candidates.
  canon=$(cd -- "$dir" 2>/dev/null && pwd -P) || canon=''
  [ -z "$canon" ] || BUDGETED_CACHES="${BUDGETED_CACHES}${canon}"$'\n'

  if ! cache_mb=$(size_mb "$dir"); then
    # Kept, but not examined: the run must say so with exit 2, not a clean 0 (monorepo#3819).
    unknown=$((unknown + 1))
    log "${label} size unmeasurable — keeping"
    return 0
  fi

  budget_mb=$((CACHE_BUDGET_GB * 1024))
  log "${label} ${dir} = ${cache_mb} MB (budget ${budget_mb} MB)"

  if [ "$cache_mb" -le "$budget_mb" ]; then
    log "${label} within budget — keeping (a warm cache is worth more than the space)"
    return 0
  fi

  # The budget says this cache is worth trimming; liveness says whether it is safe to.
  # `go clean` empties the cache wholesale, so a build reading it mid-sweep loses files
  # from under itself. The tree sweep's own checks run later and only on its candidates,
  # so this cache is asked about here: from the snapshot now, and afresh before the clean.
  #
  # Checked BEFORE the mode branch so the dry-run projection matches what apply would do.
  # The scheduled sibling runs dry-run, so a summary promising space that apply would then
  # keep is the same class of defect as one that omits space it would reclaim.
  if dir_in_use "$dir"; then
    log "${label} ${dir} in use by a live process — keeping"
    return 0
  fi

  if [ "$MODE" != apply ]; then
    # Count the projection, exactly as the tree sweep below does for a WOULD REAP. Without
    # this the dry-run summary reports the tree total alone and silently omits the caches --
    # which are the larger half. Measured on the real host: the log said GOMODCACHE would
    # reclaim ~34794 MB while the summary beneath it read "would reclaim=~43 MB". Dry-run is
    # the mode the scheduled sibling runs, so that summary is the line an operator actually
    # reads to decide whether reclaiming is worth doing at all.
    reclaimed_mb=$((reclaimed_mb + cache_mb))
    log "${label} would be cleaned (over budget), ~${cache_mb} MB"
    return 0
  fi

  # dir_in_use answered from the snapshot taken at the start of the run, and `du` over this
  # cache alone takes minutes: ample time for a build to start and open files in it. Ask
  # again, about this cache only, immediately before emptying it -- the late re-check the
  # tree sweep and the golangci-lint cache already make (monorepo#3710). A probe that finds
  # a holder, or cannot finish, keeps the cache.
  if ! still_idle "$dir"; then
    log "${label} ${dir} in use at removal time — keeping"
    return 0
  fi

  if "$go_bin" clean "$clean_flag" 2>/dev/null; then
    reclaimed_mb=$((reclaimed_mb + cache_mb))
    log "${label} cleaned, reclaimed ~${cache_mb} MB"
  else
    log "${label} clean FAILED — keeping"
  fi
}

# BUDGETED_CACHES lists, by resolved path, every cache reclaim_go_cache decided.
BUDGETED_CACHES=''
if go_bin=$(find_go); then
  # The BUILD cache is the largest single consumer (55 GB when the host filled). The
  # MODULE cache is the second (34 GB) and is named by the issue's acceptance criteria;
  # leaving it out would let a third of the reclaimable space keep growing unowned.
  reclaim_go_cache GOCACHE GOCACHE -cache
  reclaim_go_cache GOMODCACHE GOMODCACHE -modcache
else
  log 'no go binary found (PATH or known locations) — skipping Go cache reclamation'
fi

# ---------------------------------------------------------------------------
# 2. Idle per-run trees under the temp root.
#
# Until monorepo#4136 this matched four name prefixes (codex-*, war-*, dpc-*, ksail-*) and
# aged them in whole days. Both halves let the host fill: of the trees one to three days
# old on 2026-10-12, 7 GB carried none of those prefixes (platform-*, portfolio*, kata-*,
# r49-* and dozens more) and so were never reaped at any age, and the day-based age kept
# three to four days of a ~10 GB/day churn standing.
#
# So the rule is inverted. Every directory directly under the temp root that this user
# owns is a candidate once NOTHING in it was written for RUN_TREE_MIN_AGE_HOURS, except:
#   * a name on the keep-list below (session roots, system and socket dirs, and the trees
#     another step here budgets under its own rule);
#   * a marked cache, which (2b) judges by its entries;
#   * a tree that holds a mount point, or a socket, FIFO or device anywhere inside it: a
#     listener's files are not reported by lsof when another user's process holds them;
#   * a tree with any entry modified within the threshold, however deep. The top-level
#     mtime alone stays old while a run writes underneath it.
# Every guard in sweep_candidate still applies on top.
# ---------------------------------------------------------------------------

holds_open() {
  # Fail closed: without a usable snapshot, report "in use" so the tree is kept.
  #
  # The test is a literal, position-1 prefix match against the snapshot, which is what
  # makes a NESTED holder visible. Both halves were verified against a live holder:
  #   * a holder almost never has the top directory itself open — it holds a file, or has
  #     its cwd, somewhere beneath it. `lsof -- <dir>` reports only that exact node, so
  #     such a tree was reported free and reaped while genuinely in use. A shared Go cache
  #     is exactly this shape: entries land in subdirectories, so the top-level mtime goes
  #     stale while builds are still reading and writing underneath it.
  #   * `lsof +D <dir>` does see into the subtree, yet still exits 1 while PRINTING the
  #     holding processes — so an exit-status test calls the tree free at the very moment
  #     lsof is naming who is using it. Judge the rows, never the status.
  # `index()` is a literal match, so a path containing regex metacharacters cannot make
  # this silently match the wrong tree — or nothing at all.
  # lsof reports PHYSICAL paths, so compare on the resolved path. A tree whose real
  # path cannot be resolved is KEPT.
  local path=$1 canon
  [ "$LSOF_OK" -eq 1 ] || return 0
  canon=$(cd -- "$path" 2>/dev/null && pwd -P) || return 0
  [ -n "$canon" ] || return 0
  # NO early `exit` in the match rule. Under `set -o pipefail`, an awk that exits on its
  # first hit closes the pipe, printf takes SIGPIPE, and the PIPELINE reports 141 -- which
  # this function reads as "not in use", and the caller then DELETES. Measured on a
  # ~20k-line snapshot: the early-exit form returns 141 on a genuine match, while the same
  # program over a short snapshot returns 0, so the bug only bites once the host is busy.
  # Scanning to EOF costs microseconds and is the only form whose status means what it says.
  printf "%s\n" "$LSOF_SNAPSHOT" |
    awk -v p="$canon" 'index($0, p "/") == 1 || $0 == p { found = 1 } END { exit !found }'
}

own_session_tree() {
  # Never reap the tree this very process is running out of.
  #
  # Compare RESOLVED paths, for the same reason holds_open does. On macOS the usual temp
  # roots are symlinks (/tmp -> /private/tmp, /var -> /private/var), so TMPDIR and the
  # candidate routinely name one directory in two spellings, and a lexical match misses
  # it. holds_open does NOT compensate here: TMPDIR by itself holds no file open, so a
  # session tree that has not been written to yet reads as idle and is reaped out from
  # under the very run that owns it.
  #
  # A path that cannot be resolved is treated as ours, so an unreadable candidate is kept
  # rather than deleted -- the same fail-closed direction as every other rule here.
  local path=$1 canon dir resolved
  canon=$(cd -- "$path" 2>/dev/null && pwd -P) || return 0
  [ -n "$canon" ] || return 0
  for dir in "${TMPDIR:-}" "$PWD"; do
    [ -n "$dir" ] || continue
    resolved=$(cd -- "$dir" 2>/dev/null && pwd -P) || continue
    [ -n "$resolved" ] || continue
    case "$resolved/" in
      "$canon"/*) return 0 ;;
    esac
  done
  return 1
}

# claude_session_live says whether the Claude Code session with this id is still running (2d).
#
# Idle and open-file checks do not prove a session has ended: a session can sit open for a day
# without writing to, or holding open, anything in its folder (monorepo#5019 review). Claude
# Code registers each running process as <pid>.json, carrying its sessionId, in its sessions
# directory, and removes the file when the process exits. A session is live when a registry
# file names it and that pid is running.
#   0 live, 1 not live, 2 unknown: no readable registry, an entry that cannot be read, a file
#   name that is not a pid, or a pid whose state the probe cannot establish.
# Unknown keeps the folder: the same fail-closed direction as every other rule here.
#
# The pid is probed with the `kill -0` builtin, never an external `ps`: only ESRCH ("No such
# process") proves the process is gone. Success, or EPERM (it exists under another user), is
# live; any other outcome is unknown. A failing `ps` read exactly like an absent process.
pid_state() {
  local msg
  msg=$(LC_ALL=C kill -0 "$1" 2>&1) && return 0
  case "$msg" in
    *'No such process'*) return 1 ;;
    *'Operation not permitted'*) return 0 ;;
    *) return 2 ;;
  esac
}

claude_session_live() {
  local id=$1 entry pid rc
  [ -n "$id" ] && [ -d "$CLAUDE_SESSIONS_DIR" ] && [ -r "$CLAUDE_SESSIONS_DIR" ] &&
    [ -x "$CLAUDE_SESSIONS_DIR" ] || return 2
  for entry in "$CLAUDE_SESSIONS_DIR"/*.json; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    [ -f "$entry" ] && [ -r "$entry" ] || return 2
    grep -qE "\"sessionId\"[[:space:]]*:[[:space:]]*\"${id}\"" "$entry" 2> /dev/null
    rc=$?
    case "$rc" in
      0) ;;
      1) continue ;;
      *) return 2 ;;
    esac
    pid=${entry##*/}
    pid=${pid%.json}
    case "$pid" in
      '' | *[!0-9]*) return 2 ;;
    esac
    pid_state "$pid"
    case "$?" in
      0) return 0 ;;
      1) ;;
      *) return 2 ;;
    esac
  done
  return 1
}

# tree_in_use asks the liveness snapshot about one tree, at the scope its root needs.
#   temp-root  holds_open: the snapshot narrowed to TMPDIR_ROOT, for the per-run sweep.
#   host       dir_in_use: the whole snapshot. The Go work-dir sweep MUST use this one:
#              the per-user temp dir is not under TMPDIR_ROOT, so the narrowed snapshot
#              would report every tree there as idle.
# An unknown scope reports "in use", so a caller's typo keeps the tree.
tree_in_use() {
  case "$2" in
    temp-root) holds_open "$1" ;;
    host) dir_in_use "$1" ;;
    *) return 0 ;;
  esac
}

# sweep_candidate reaps or keeps ONE candidate tree under the rules every sweep shares.
# Both sweeps go through it, so their guards cannot drift apart.
#
#   $1  the candidate tree
#   $2  the liveness scope for tree_in_use: temp-root or host
#   $3  optional: run-cache, which repeats the marked-cache hold check just before removal;
#       or budget-cache, for a marked Go cache over its budget while still written to (2b). Its
#       late check re-reads the marker but NOT the idle rule, which such a cache fails by
#       definition, and it is emptied (empty_marked_cache) rather than removed;
#       or run-tree / go-work, for a tree under a shared temp root, which repeats tree_guard
#       against a mount table read just before removal (run-tree with the recency rule);
#       or modcache, for a fallback module cache (2c), which asks again whether a Go toolchain
#       process runs
#   $4  optional: the tree's size in MB, when the caller has already measured it
sweep_candidate() {
  local tree=$1 scope=$2 tree_mb=${4:-} late_hold late_kind late_minutes late_points
  [ -n "$tree" ] || return 0
  [ -d "$tree" ] || return 0
  if own_session_tree "$tree"; then
    kept=$((kept + 1))
    return 0
  fi
  if tree_in_use "$tree" "$scope"; then
    kept=$((kept + 1))
    log "KEEP  (in use)        $tree"
    return 0
  fi
  if [ -z "$tree_mb" ] && ! tree_mb=$(size_mb "$tree"); then
    # Kept, but not examined: a tree whose size could not be read is UNKNOWN, never a clean KEEP.
    unknown=$((unknown + 1))
    log "UNKNOWN (unmeasurable) $tree"
    return 0
  fi
  if [ "$MODE" = apply ]; then
    # Everything above was decided from the up-front snapshot, which by now is minutes
    # old. Ask once more, about this tree alone, before destroying it.
    if ! still_idle "$tree"; then
      kept=$((kept + 1))
      log "KEEP  (in use, late)  $tree"
      return 0
    fi
    # The shared-root guards were read minutes ago too, and the open-file probe covers
    # neither: a run can write a file and close it again, and a volume can be mounted,
    # between the first look and this one. Both are asked again here, against a mount
    # table read now, before anything is removed (monorepo#4136).
    if [ "${3:-}" = run-tree ] || [ "${3:-}" = go-work ]; then
      late_minutes=''
      [ "$3" != run-tree ] || late_minutes=$((RUN_TREE_MIN_AGE_HOURS * 60))
      if ! late_points=$(read_mount_points); then
        unknown=$((unknown + 1))
        log "UNKNOWN (mount table unreadable, late) $tree"
        return 0
      fi
      tree_guard "$tree" "$late_points" "$late_minutes"
      case "$?" in
        0) ;;
        1)
          kept=$((kept + 1))
          log "KEEP  (${TREE_GUARD_WHY}, late) $tree"
          return 0
          ;;
        *)
          unknown=$((unknown + 1))
          log "UNKNOWN (${TREE_GUARD_WHY}, late) $tree"
          return 0
          ;;
      esac
    fi
    # A marked cache can be written to without any file staying open across both lsof probes,
    # so its own recency (and, for a lint cache, a running linter) is asked again here too.
    if [ "${3:-}" = run-cache ]; then
      late_hold=$(run_cache_hold "$tree" late)
      case "$late_hold" in
        '') ;;
        unknown)
          unknown=$((unknown + 1))
          log "UNKNOWN (scan failed, cache not examined) $tree"
          return 0
          ;;
        *)
          kept=$((kept + 1))
          log "KEEP  (busy, late)    $tree"
          return 0
          ;;
      esac
    fi
    # A fallback module cache (2c) is asked about the toolchain again, from a fresh table: a build
    # that started while the caches were measured is only in that one.
    if [ "${3:-}" = modcache ]; then
      case "$(fallback_modcache_hold late)" in
        '') ;;
        running)
          kept=$((kept + 1))
          log "KEEP  (go running, late) $tree"
          return 0
          ;;
        *)
          unknown=$((unknown + 1))
          log "UNKNOWN (process table unreadable, late) $tree"
          return 0
          ;;
      esac
    fi
    if [ "${3:-}" = budget-cache ]; then
      # The marker is what licenses emptying this directory, so it is read again through the
      # same bounded reader: a README that changed or vanished since the listing keeps the tree.
      if ! late_kind=$(run_cache_kind "$tree") || [ "$late_kind" != go ]; then
        unknown=$((unknown + 1))
        log "UNKNOWN (marker changed, cache not examined) $tree"
        return 0
      fi
      empty_marked_cache "$tree" "$tree_mb"
      return 0
    fi
    # Go marks every file under a module cache read-only, so a plain `rm -rf` stops
    # partway. That is worse than skipping the tree: the partial delete bumps its
    # mtime, the age filter then never selects it again, and the remnant is orphaned
    # forever. Restore write permission first so removal is all-or-nothing in practice.
    chmod -R u+w -- "$tree" 2>/dev/null || true
    if rm -rf -- "$tree" 2>/dev/null && [ ! -e "$tree" ]; then
      removed=$((removed + 1))
      reclaimed_mb=$((reclaimed_mb + tree_mb))
      log "REAP  ${tree_mb} MB  $tree"
    else
      kept=$((kept + 1))
      log "KEEP  (remove failed) $tree"
    fi
  else
    removed=$((removed + 1))
    reclaimed_mb=$((reclaimed_mb + tree_mb))
    log "WOULD REAP ${tree_mb} MB  $tree"
  fi
}

# empty_marked_cache <dir> <size-mb> empties a marked cache and keeps the directory and its README,
# as reclaim_lint_cache and `go clean -cache` do. It is only reached through sweep_candidate, after
# every guard there.
#
# Emptied, not removed, because this cache is still in use between runs: a lane's GOCACHE names
# the directory, so it keeps the mode and owner the lane created it with, and the README keeps
# identifying it to the next sweep -- which then reports its size again, and reaps it whole under
# the idle rule once the lane stops using it.
empty_marked_cache() {
  local tree=$1 tree_mb=$2 leftover after_mb
  chmod -R u+w -- "$tree" 2>/dev/null || true
  find "$tree" -mindepth 1 -maxdepth 1 ! -name README -exec rm -rf -- {} + 2>/dev/null
  # Judged by what is LEFT, not by find's status (see reclaim_lint_cache).
  if leftover=$(find "$tree" -mindepth 1 -maxdepth 1 ! -name README 2>/dev/null) &&
    [ -z "$leftover" ]; then
    removed=$((removed + 1))
    reclaimed_mb=$((reclaimed_mb + tree_mb))
    log "REAP  ${tree_mb} MB  (emptied, README kept) $tree"
  elif after_mb=$(size_mb "$tree") && [ "$after_mb" -lt "$tree_mb" ]; then
    kept=$((kept + 1))
    reclaimed_mb=$((reclaimed_mb + tree_mb - after_mb))
    log "KEEP  (empty incomplete, reclaimed ~$((tree_mb - after_mb)) MB) $tree"
  else
    kept=$((kept + 1))
    log "KEEP  (remove failed) $tree"
  fi
}

# run_cache_kind <dir> prints `go` or `lint` when <dir>'s README opens with that tool's cache marker
# as its exact first line, and `none` otherwise; it returns 2 when the README could not be read.
# This is the ONE place a marker is read, so every decision uses the same fail-closed, bounded
# answer:
#   * the README must be a regular file that is not a symlink: a FIFO, a device or a link to a
#     stream would block the read, and any temp-root entry could plant one to stall the sweep;
#   * only the first 512 bytes are read: an unrelated README may be huge or still growing;
#   * the first line must BE the marker, not merely quote it: an unrelated directory whose README
#     mentions the sentence is not a regenerable cache.
# A cache whose marker was never read was never examined, so callers count a 2 as UNKNOWN.
run_cache_kind() {
  local readme="$1/README" prefix first
  # A directory this run cannot list or search hides its README: that is "not examined", never
  # "no marker".
  if [ ! -r "$1" ] || [ ! -x "$1" ]; then
    return 2
  fi
  if [ ! -f "$readme" ] || [ -L "$readme" ]; then
    printf none
    return 0
  fi
  prefix=$(head -c 512 -- "$readme" 2>/dev/null) || return 2
  first=${prefix%%$'\n'*}
  case "$first" in
    "$GO_CACHE_MARKER") printf go ;;
    "$LINT_CACHE_MARKER") printf lint ;;
    *) printf none ;;
  esac
}

# is_run_cache <dir> returns 0 for a marked cache, 1 for none, and 2 when the README could not
# be read (run_cache_kind).
is_run_cache() {
  local kind
  kind=$(run_cache_kind "$1") || return 2
  [ "$kind" != none ]
}

# Names never considered, as shell patterns:
#   claude-*     Claude Code session roots; live scratchpads and task output sit below them,
#                and (2b) reclaims the marked caches inside.
#   .*           hidden system dirs (.X11-unix, .font-unix, ...).
#   com.apple.*  launchd listener and system-service dirs.
#   tmux-* ssh-* multiplexer and agent socket dirs.
#   go-mod-*     per-lane fallback module caches, budgeted by (2c).
# BUILD_CACHE_RECLAIM_RUN_TREE_KEEP adds more, colon-separated.
RUN_TREE_KEEP_NAMES=('claude-*' '.*' 'com.apple.*' 'tmux-*' 'ssh-*' 'go-mod-*')
if [ -n "${BUILD_CACHE_RECLAIM_RUN_TREE_KEEP:-}" ]; then
  IFS=: read -r -a run_tree_keep_extra <<<"$BUILD_CACHE_RECLAIM_RUN_TREE_KEEP"
  for keep_pattern in "${run_tree_keep_extra[@]}"; do
    [ -z "$keep_pattern" ] || RUN_TREE_KEEP_NAMES+=("$keep_pattern")
  done
fi

run_tree_kept_name() {
  local name=$1 pattern suffix
  # Go's own work dirs are left to (4), whose toolchain check knows a live build from an
  # orphan. Only the exact shape the go command creates, as there.
  case "$name" in
    go-build*) suffix=${name#go-build} ;;
    go-link-*) suffix=${name#go-link-} ;;
    *) suffix=x ;;
  esac
  case "$suffix" in
    '' | *[!0-9]*) ;;
    *) return 0 ;;
  esac
  for pattern in "${RUN_TREE_KEEP_NAMES[@]}"; do
    # shellcheck disable=SC2254 # the keep-list holds patterns; matching them as patterns is the point
    case "$name" in
      $pattern) return 0 ;;
    esac
  done
  return 1
}

# SAFE_NAME_CHARS is every character a candidate's NAME may contain. A name with anything
# else -- a space, a newline, a bracket, a quote -- is never considered, by any step that
# lists a shared temp root. This is a whitelist on purpose: the listings below are read a
# line at a time and the mount table is matched as text, and review kept finding one more
# spelling that breaks one or the other (a newline that splits a name into two paths, a
# name that looks like the end of a mount record). Admitting only names that cannot carry
# such a spelling closes the class instead of the next instance. Every run directory the
# lanes create fits; the letters are spelled out because a range such as a-z follows the
# locale, and bash 3.2 under en_US.UTF-8 reads it as including capitals or not by collation.
SAFE_NAME_CHARS='abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+@=-'

# safe_path <resolved-path>: 0 when every character is a safe name character or a slash.
safe_path() {
  case "$1" in
    '' | *[!/${SAFE_NAME_CHARS}]*) return 1 ;;
  esac
  return 0
}

# read_mount_points prints the host's mount table, one record per line, keeping only the
# records that name an absolute mount point. Removing a tree that holds a mount point
# would delete the mounted volume's contents, not temp files. It returns 1 when the table
# cannot be read OR holds no such record: a host always has at least its root mounted, so
# an empty result means the output was not understood, never "no mounts".
#
# The records are kept WHOLE. macOS prints `<dev> on <path> (<opts>)` and Linux
# `<dev> on <path> type <fs> (<opts>)`, and neither can be split into fields reliably: a
# device name may contain ` on `, and a path may contain ` (` or ` type `. mount_at_or_below
# therefore asks a question that needs no split.
read_mount_points() {
  local table points
  table=$(mount 2>/dev/null) || return 1
  [ -n "$table" ] || return 1
  points=$(printf '%s\n' "$table" | awk 'index($0, " on /") > 0') || return 1
  [ -n "$points" ] || return 1
  printf '%s\n' "$points"
}

# MOUNTS_OK is tracked apart from the contents, as LSOF_OK is: a failed read must keep
# every tree. This is the up-front reading; sweep_candidate reads the table AGAIN just
# before a removal, because a volume can be mounted while the sweep runs.
MOUNTS_OK=0
MOUNT_POINTS=''
if MOUNT_POINTS=$(read_mount_points); then
  MOUNTS_OK=1
fi

# mount_at_or_below <tree> <mount-records>: 0 when a record mounts something at the tree
# or below it, 1 when none does, 2 when that cannot be told. It looks for the text
# ` on <tree>/` anywhere in a record, or ` on <tree>` at its end or before a space. Because
# the resolved tree is required to be a safe path, that text cannot be produced by anything
# but a mount point at or below the tree, wherever the record's fields really divide; an
# odd device name or mount path can only make it answer "mounted" for a tree that is not,
# which keeps the tree. A tree that cannot be resolved, or whose resolved path is not a
# safe path, is "not examined".
mount_at_or_below() {
  local canon
  canon=$(cd -- "$1" 2>/dev/null && pwd -P) || return 2
  safe_path "$canon" || return 2
  printf '%s\n' "$2" |
    awk -v p=" on $canon" '
      { i = index($0, p)
        while (i > 0) {
          rest = substr($0, i + length(p))
          if (rest == "" || substr(rest, 1, 1) == "/" || substr(rest, 1, 1) == " ") found = 1
          $0 = substr($0, i + 1); i = index($0, p)
        } }
      END { exit !found }'
}

# path_at_or_below <tree> <list>: 0 when a path in the newline-separated list is the tree
# or lies below it, 1 when none is, 2 when the tree cannot be resolved -- which is "not
# examined", never either answer. Compared on the resolved path, for the reason holds_open
# gives, and scanned to EOF for the reason it gives too.
path_at_or_below() {
  local canon
  canon=$(cd -- "$1" 2>/dev/null && pwd -P) || return 2
  [ -n "$canon" ] || return 2
  printf '%s\n' "$2" |
    awk -v p="$canon" 'index($0, p "/") == 1 || $0 == p { found = 1 } END { exit !found }'
}

# tree_guard <tree> <mount-points> <recent-minutes or empty> applies the guards a tree
# under a SHARED temp root needs, in one place, so the first look and the look just before
# removal cannot drift apart:
#   * it holds no mount point;
#   * it holds no socket, FIFO or device;
#   * with <recent-minutes>, nothing in it was modified within that many minutes.
# ONE walk answers the last two and stops at the first hit. A walk that could not read
# part of the tree has not shown it idle, so its status is checked before its output.
# Returns 0 clear, 1 keep, 2 not examined; TREE_GUARD_WHY says why for 1 and 2.
#
# The walk also stops at any entry ANOTHER user owns. The listing only shows that this user
# owns the top directory, and owning a directory is enough to unlink what others put in it,
# so without this a tree would take another account's files with it.
TREE_GUARD_WHY=''
OWN_UID=$(id -u 2>/dev/null) || OWN_UID=''
tree_guard() {
  local tree=$1 points=$2 minutes=$3 hit rc foreign
  TREE_GUARD_WHY=''
  if [ -z "$OWN_UID" ]; then
    TREE_GUARD_WHY='own user id unreadable'
    return 2
  fi
  mount_at_or_below "$tree" "$points"
  rc=$?
  case "$rc" in
    0)
      TREE_GUARD_WHY='mount point'
      return 1
      ;;
    1) ;;
    *)
      TREE_GUARD_WHY='mount check failed'
      return 2
      ;;
  esac
  if [ -n "$minutes" ]; then
    hit=$(find "$tree" \( -type s -o -type p -o -type b -o -type c \
      -o ! -user "$OWN_UID" -o -mmin "-${minutes}" \) -print -quit 2>/dev/null) || rc=2
  else
    hit=$(find "$tree" \( -type s -o -type p -o -type b -o -type c \
      -o ! -user "$OWN_UID" \) -print -quit 2>/dev/null) || rc=2
  fi
  if [ "$rc" -eq 2 ]; then
    TREE_GUARD_WHY='scan failed'
    return 2
  fi
  [ -n "$hit" ] || return 0
  if [ -S "$hit" ] || [ -p "$hit" ] || [ -b "$hit" ] || [ -c "$hit" ]; then
    TREE_GUARD_WHY='socket or device inside'
  elif ! foreign=$(find "$hit" -maxdepth 0 ! -user "$OWN_UID" -print 2>/dev/null); then
    TREE_GUARD_WHY='scan failed'
    return 2
  elif [ -n "$foreign" ]; then
    TREE_GUARD_WHY="another user's file inside"
  else
    TREE_GUARD_WHY='written recently'
  fi
  return 1
}

# PROTECTED_DIRS is every directory another step here judges under its own rule, resolved:
# the Go build and module caches, golangci-lint's cache when it is configured by path, and
# the per-user temp dir (which holds Go's work dirs and the browser profiles). Any of them
# can be configured to sit under the temp root, where this step would otherwise remove an
# idle one -- or its parent -- before the step that knows what it is has looked. A go
# command that cannot answer leaves the list unknown, and then no tree is examined.
#
# PROTECTED_CACHE_DIRS is the caches alone. A cache can also be configured AT or ABOVE the
# temp root, and then its own entries are the directories listed here: a tree at or below
# one of them is that cache's content, which only the step that budgets it may remove. The
# per-user temp dir is left out of this second list on purpose, since it may equal the temp
# root, where the trees below it are exactly what this step is for.
PROTECTED_OK=1
PROTECTED_DIRS=''
PROTECTED_CACHE_DIRS=''

# Read the native user/global cache setting, never a project's .npmrc. An absolute
# executable is retained for both reads and the clean, so PATH cannot select a different
# tool between them. npm's sibling node must also be visible to its /usr/bin/env shebang.
NPM_BIN=''
NPM_CACHE_ROOT=''
if [ "${BUILD_CACHE_RECLAIM_NPM_CLI:-npm}" != off ]; then
  npm_requested=${BUILD_CACHE_RECLAIM_NPM_CLI:-npm}
  npm_candidate=$(command -v "$npm_requested" 2>/dev/null) || npm_candidate=''
  if [ "$npm_requested" = npm ]; then
    for npm_candidate in "$npm_candidate" /opt/homebrew/bin/npm /usr/local/bin/npm; do
      [[ "$npm_candidate" = /* ]] && [ -x "$npm_candidate" ] || continue
      NPM_BIN=$npm_candidate
      break
    done
  elif [[ "$npm_candidate" = /* ]] && [ -x "$npm_candidate" ]; then
    NPM_BIN=$npm_candidate
  else
    log 'UNKNOWN: configured npm executable unavailable; no fallback selected'
    PROTECTED_OK=0
    unknown=$((unknown + 1))
  fi
fi
npm_command() {
  local logs_dir rc=0
  # logs-max=0 disables new logs but npm still prunes OLD logs. Redirect its log
  # lifecycle to our own private scratch, so even a read/dry-run preserves user logs.
  logs_dir=$(mktemp -d "$TMPDIR_ROOT/.npm-reclaim-logs.XXXXXX" 2>/dev/null) || return 2
  PATH="${NPM_BIN%/*}:$PATH" "$NPM_BIN" --global --ignore-scripts --logs-max=0 \
    --logs-dir="$logs_dir" "$@" || rc=$?
  if ! rm -rf -- "$logs_dir"; then
    log 'UNKNOWN: npm private log cleanup failed' >&2
    return 2
  fi
  return "$rc"
}
npm_cache_root() {
  npm_command config get cache
}
if [ -n "$NPM_BIN" ]; then
  if NPM_CACHE_ROOT=$(npm_cache_root 2>/dev/null) &&
    [[ "$NPM_CACHE_ROOT" = /* ]] && safe_path "$NPM_CACHE_ROOT"; then
    :
  else
    log 'UNKNOWN: npm cache setting could not be read safely; keeping its cache and per-run trees'
    NPM_CACHE_ROOT=''
    PROTECTED_OK=0
    unknown=$((unknown + 1))
  fi
fi

protect_dir() {
  local resolved kind=${2:-}
  case "$1" in
    /*) ;;
    *) return 0 ;;
  esac
  # A path that does not exist cannot be inside a candidate.
  resolved=$(cd -- "$1" 2>/dev/null && pwd -P) || return 0
  PROTECTED_DIRS="${PROTECTED_DIRS}${resolved}"$'\n'
  [ "$kind" != cache ] || PROTECTED_CACHE_DIRS="${PROTECTED_CACHE_DIRS}${resolved}"$'\n'
}

# below_protected_cache <tree>: 0 when the tree is one of the protected caches or lies
# below one, 1 when it does not, 2 when the tree cannot be resolved.
below_protected_cache() {
  local canon
  canon=$(cd -- "$1" 2>/dev/null && pwd -P) || return 2
  [ -n "$canon" ] || return 2
  printf '%s\n' "$PROTECTED_CACHE_DIRS" |
    awk -v p="$canon" '$0 != "" && ($0 == p || index(p, ($0 == "/" ? "" : $0) "/") == 1) { found = 1 } END { exit !found }'
}
protect_dir "${GOCACHE:-}" cache
protect_dir "${GOMODCACHE:-}" cache
protect_dir "${GOLANGCI_LINT_CACHE:-}" cache
protect_dir "$NPM_CACHE_ROOT" cache
protect_dir "$GO_TMP_ROOT"
protect_dir "${GO_TMP_ROOT}/rod"
if [ -n "${go_bin:-}" ]; then
  for protected_var in GOCACHE GOMODCACHE; do
    if protected_dir=$("$go_bin" env "$protected_var" 2>/dev/null); then
      protect_dir "$protected_dir" cache
    else
      PROTECTED_OK=0
    fi
  done
fi

# loose_file_open <file>: 0 when the up-front snapshot names the file -- open, or a running
# executable, which lsof reports among its open paths -- and 1 when it does not. An exact match
# on the resolved path, scanned to EOF for the reason holds_open gives. No usable snapshot, or a
# directory that cannot be resolved, reports "open", so the file is kept.
loose_file_open() {
  local file=$1 dir canon
  [ "$LSOF_OK" -eq 1 ] || return 0
  dir=$(cd -- "${file%/*}" 2>/dev/null && pwd -P) || return 0
  [ -n "$dir" ] || return 0
  canon="${dir%/}/${file##*/}"
  # A row may carry a suffix after the path (" (host:/export)" on a network mount), so a
  # row that starts with the path and a space names it too.
  printf '%s\n' "$LSOF_SNAPSHOT" |
    awk -v p="$canon" '$0 == p || index($0, p " ") == 1 { found = 1 } END { exit !found }'
}

# loose_file_still_idle <file>: 0 only when, asked again just before removal, the path is
# still a plain file this user owns with one link, still unwritten for the idle threshold,
# and no process holds it. Every other answer, including a probe that printed diagnostics,
# keeps it -- the same direction as still_idle.
loose_file_still_idle() {
  local file=$1 again errfile rows diagnostics
  [ -n "$LSOF_BIN" ] || return 1
  [ -n "$OWN_UID" ] || return 1
  # No -H: a path that became a symlink is type l, never type f.
  again=$(find "$file" -maxdepth 0 -type f -user "$OWN_UID" -links 1 \
    "${LOOSE_AGE_ARGS[@]}" -print 2>/dev/null) || return 1
  [ "$again" = "$file" ] || return 1
  errfile=$(mktemp 2>/dev/null) || return 1
  rows=$("$LSOF_BIN" -Fn -- "$file" 2>"$errfile" | sed -n 's/^n//p')
  diagnostics=$(cat -- "$errfile" 2>/dev/null)
  rm -f -- "$errfile"
  [ -z "$rows" ] || return 1
  [ -z "$diagnostics" ] || return 1
  return 0
}

# sweep_loose_file reaps or keeps ONE loose file directly under the temp root (2a). The
# listing has already applied the owner, link-count, name, size and idle rules; this asks
# the liveness snapshot, measures, and in apply mode asks everything again before removal.
sweep_loose_file() {
  local file=$1 file_mb
  if loose_file_open "$file"; then
    kept=$((kept + 1))
    log "KEEP  (in use)        $file"
    return 0
  fi
  if ! file_mb=$(size_mb "$file"); then
    unknown=$((unknown + 1))
    log "UNKNOWN (unmeasurable) $file"
    return 0
  fi
  if [ "$MODE" = apply ]; then
    if ! loose_file_still_idle "$file"; then
      kept=$((kept + 1))
      log "KEEP  (in use or changed, late) $file"
      return 0
    fi
    if rm -f -- "$file" 2>/dev/null && [ ! -e "$file" ] && [ ! -L "$file" ]; then
      removed=$((removed + 1))
      reclaimed_mb=$((reclaimed_mb + file_mb))
      log "REAP  ${file_mb} MB  $file"
    else
      kept=$((kept + 1))
      log "KEEP  (remove failed) $file"
    fi
  else
    removed=$((removed + 1))
    reclaimed_mb=$((reclaimed_mb + file_mb))
    log "WOULD REAP ${file_mb} MB  $file"
  fi
}

run_trees_recent=0
if [ "$CACHE_ONLY" -eq 0 ] && [ -d "$TMPDIR_ROOT" ]; then
  if ! run_tree_uid=$(id -u 2>/dev/null) || [ -z "$run_tree_uid" ]; then
    unknown=$((unknown + 1))
    log "UNKNOWN (own user id unreadable) $TMPDIR_ROOT: per-run trees not examined"
  elif [ "$MOUNTS_OK" -ne 1 ]; then
    unknown=$((unknown + 1))
    log "UNKNOWN (mount table unreadable) $TMPDIR_ROOT: per-run trees not examined"
  elif [ "$PROTECTED_OK" -ne 1 ]; then
    unknown=$((unknown + 1))
    log "UNKNOWN (go env failed) $TMPDIR_ROOT: per-run trees not examined"
  elif ! run_trees=$(find -H "$TMPDIR_ROOT" -mindepth 1 -maxdepth 1 -type d \
    -user "$run_tree_uid" ! -name "*[!${SAFE_NAME_CHARS}]*" \
    -mmin "+$((RUN_TREE_MIN_AGE_HOURS * 60))" 2>/dev/null); then
    # A listing that failed part-way names only some of the trees; none is judged from it.
    unknown=$((unknown + 1))
    log "UNKNOWN (scan failed) $TMPDIR_ROOT: per-run trees not examined"
  else
    while IFS= read -r tree; do
      [ -n "$tree" ] || continue
      # The listing admits only safe names, so a line is one whole path. Asked again here,
      # with the direct-child shape, so nothing but such a path is ever a candidate.
      run_tree_name=${tree##*/}
      case "$run_tree_name" in
        '' | *[!${SAFE_NAME_CHARS}]*) continue ;;
      esac
      [ "$tree" = "${TMPDIR_ROOT%/}/${run_tree_name}" ] || continue
      if run_tree_kept_name "${tree##*/}"; then continue; fi
      # A marked cache is left to (2b), whose idle rule looks at its entries.
      if is_run_cache "$tree"; then continue; else marker_rc=$?; fi
      if [ "$marker_rc" -eq 2 ]; then
        unknown=$((unknown + 1))
        log "UNKNOWN (marker unreadable, cache not examined) $tree"
        continue
      fi
      path_at_or_below "$tree" "$PROTECTED_DIRS"
      case "$?" in
        0) continue ;;
        1) ;;
        *)
          unknown=$((unknown + 1))
          log "UNKNOWN (unresolvable, tree not examined) $tree"
          continue
          ;;
      esac
      below_protected_cache "$tree"
      case "$?" in
        0) continue ;;
        1) ;;
        *)
          unknown=$((unknown + 1))
          log "UNKNOWN (unresolvable, tree not examined) $tree"
          continue
          ;;
      esac
      tree_guard "$tree" "$MOUNT_POINTS" "$((RUN_TREE_MIN_AGE_HOURS * 60))"
      case "$?" in
        0) ;;
        1)
          kept=$((kept + 1))
          if [ "$TREE_GUARD_WHY" = 'written recently' ]; then
            # Counted, not listed: most of the temp root is in this state on every sweep.
            run_trees_recent=$((run_trees_recent + 1))
          else
            log "KEEP  (${TREE_GUARD_WHY}) $tree"
          fi
          continue
          ;;
        *)
          unknown=$((unknown + 1))
          log "UNKNOWN (${TREE_GUARD_WHY}, tree not examined) $tree"
          continue
          ;;
      esac
      sweep_candidate "$tree" temp-root run-tree
    done <<EOF
$run_trees
EOF
    log "per-run trees: ${run_trees_recent} kept for a write within ${RUN_TREE_MIN_AGE_HOURS} h"
    # Said, so a directory that is never reaped for its name is not a silent leftover.
    if run_trees_unsafe=$(find -H "$TMPDIR_ROOT" -mindepth 1 -maxdepth 1 -type d \
      -user "$run_tree_uid" -name "*[!${SAFE_NAME_CHARS}]*" -print0 2>/dev/null |
      tr -dc '\000' | wc -c | tr -d ' ') && [ "${run_trees_unsafe:-0}" != 0 ]; then
      log "per-run trees: ${run_trees_unsafe} never considered for a name outside the safe set"
    fi
    # 2d. Finished Claude Code sessions' folders, <temp root>/claude-*/<project>/<session>
    # (monorepo#5018). The claude-* root stays on the keep-list above, because some session
    # under it is always live and the root itself therefore never looks idle. Its session
    # folders do, once their session ends: on 2026-11-13, 169 of them held 6.7 GB that no
    # step looked at, and kept every scheduled run below the disk floor. So each session
    # folder is judged exactly like a per-run tree: the same owner, safe-name, protected-dir,
    # mount, special-file, idle and open-file rules, then sweep_candidate, which also keeps
    # the session this process runs in. The root and the project folders are never removed.
    session_trees_recent=0
    if ! session_roots=$(find -H "$TMPDIR_ROOT" -mindepth 1 -maxdepth 1 -type d \
      -user "$run_tree_uid" -name 'claude-*' ! -name "*[!${SAFE_NAME_CHARS}]*" 2>/dev/null); then
      unknown=$((unknown + 1))
      log "UNKNOWN (scan failed) $TMPDIR_ROOT: session folders not examined"
      session_roots=''
    fi
    # Unfiltered control for the root listing: every claude-* directory, whoever owns it and
    # whatever its name, counted beside the roots that are examined.
    if session_roots_all=$(find -H "$TMPDIR_ROOT" -mindepth 1 -maxdepth 1 -type d \
      -name 'claude-*' -print0 2>/dev/null | tr -dc '\000' | wc -c | tr -d ' '); then
      session_roots_examined=0
      [ -z "$session_roots" ] ||
        session_roots_examined=$(printf '%s\n' "$session_roots" | wc -l | tr -d ' ')
      log "session roots: ${session_roots_all} claude-* under ${TMPDIR_ROOT}, ${session_roots_examined} examined"
    else
      unknown=$((unknown + 1))
      log "UNKNOWN (control scan failed) $TMPDIR_ROOT: session roots not counted"
    fi
    while IFS= read -r session_root; do
      [ -n "$session_root" ] || continue
      [ "$session_root" = "${TMPDIR_ROOT%/}/${session_root##*/}" ] || continue
      [ -L "$session_root" ] && continue
      if ! session_trees=$(find "$session_root" -mindepth 2 -maxdepth 2 -type d \
        -user "$run_tree_uid" ! -name "*[!${SAFE_NAME_CHARS}]*" \
        -mmin "+$((RUN_TREE_MIN_AGE_HOURS * 60))" 2>/dev/null); then
        unknown=$((unknown + 1))
        log "UNKNOWN (scan failed) $session_root: session folders not examined"
        continue
      fi
      # Unfiltered control: an empty filtered listing is proven only by a read that sees every
      # session folder under the root, so the two counts are reported side by side.
      if ! session_trees_all=$(find "$session_root" -mindepth 2 -maxdepth 2 -type d -print0 \
        2>/dev/null | tr -dc '\000' | wc -c | tr -d ' '); then
        unknown=$((unknown + 1))
        log "UNKNOWN (control scan failed) $session_root: session folders not examined"
        continue
      fi
      session_trees_idle=0
      [ -z "$session_trees" ] || session_trees_idle=$(printf '%s\n' "$session_trees" | wc -l | tr -d ' ')
      log "session folders: ${session_trees_all} under ${session_root}, ${session_trees_idle} idle for ${RUN_TREE_MIN_AGE_HOURS} h"
      # The idle listing is a subset of the control; more lines than the control saw folders
      # means the two reads disagree (or a name split across lines), so nothing here is judged.
      if [ "$session_trees_idle" -gt "$session_trees_all" ]; then
        unknown=$((unknown + 1))
        log "UNKNOWN (session listing disagrees with its control) $session_root: session folders not examined"
        continue
      fi
      while IFS= read -r tree; do
        [ -n "$tree" ] || continue
        # A project name holding a newline splits one find result into two lines; the second
        # does not start with the root, so it is never a candidate.
        case "$tree" in
          "${session_root}"/*) ;;
          *) continue ;;
        esac
        # Exactly <root>/<project>/<session>, every part a safe name and neither a symlink.
        case "${tree#"${session_root}"/}" in
          */*/* | *[!/${SAFE_NAME_CHARS}]*) continue ;;
          ?*/?*) ;;
          *) continue ;;
        esac
        [ -L "${tree%/*}" ] && continue
        [ -L "$tree" ] && continue
        path_at_or_below "$tree" "$PROTECTED_DIRS"
        case "$?" in
          0) continue ;;
          1) ;;
          *)
            unknown=$((unknown + 1))
            log "UNKNOWN (unresolvable, tree not examined) $tree"
            continue
            ;;
        esac
        below_protected_cache "$tree"
        case "$?" in
          0) continue ;;
          1) ;;
          *)
            unknown=$((unknown + 1))
            log "UNKNOWN (unresolvable, tree not examined) $tree"
            continue
            ;;
        esac
        tree_guard "$tree" "$MOUNT_POINTS" "$((RUN_TREE_MIN_AGE_HOURS * 60))"
        case "$?" in
          0) ;;
          1)
            kept=$((kept + 1))
            if [ "$TREE_GUARD_WHY" = 'written recently' ]; then
              session_trees_recent=$((session_trees_recent + 1))
            else
              log "KEEP  (${TREE_GUARD_WHY}) $tree"
            fi
            continue
            ;;
          *)
            unknown=$((unknown + 1))
            log "UNKNOWN (${TREE_GUARD_WHY}, tree not examined) $tree"
            continue
            ;;
        esac
        claude_session_live "${tree##*/}"
        case "$?" in
          0)
            kept=$((kept + 1))
            log "KEEP  (session still running) $tree"
            continue
            ;;
          1) ;;
          *)
            unknown=$((unknown + 1))
            log "UNKNOWN (session liveness unknown, registry ${CLAUDE_SESSIONS_DIR}, tree not examined) $tree"
            continue
            ;;
        esac
        sweep_candidate "$tree" temp-root run-tree
      done <<EOF
$session_trees
EOF
    done <<EOF
$session_roots
EOF
    log "session folders: ${session_trees_recent} kept for a write within ${RUN_TREE_MIN_AGE_HOURS} h"
    # 2a. Loose files directly under the temp root, judged by the per-run tree rules
    # (monorepo#4311). The listing above asks only for directories, so built CLI binaries,
    # test binaries, tarballs and large captures left at this level were never reclaimed at
    # any age: 3.6 GB of them on 2026-10-18. Only a plain file is a candidate: a symlink,
    # socket, FIFO or device is never listed, and nor is a file with a second hard link,
    # since removing one name frees nothing and surprises whoever holds the other.
    loose_size_args=()
    if [ "$LOOSE_FILE_MIN_MB" -gt 0 ]; then
      # Bytes, with the `c` suffix BSD and GNU find both read the same way: more than one
      # byte short of LOOSE_FILE_MIN_MB MiB is at least that size.
      loose_size_args=(-size "+$((LOOSE_FILE_MIN_MB * 1048576 - 1))c")
    fi
    if ! loose_files=$(find -H "$TMPDIR_ROOT" -mindepth 1 -maxdepth 1 -type f \
      -user "$run_tree_uid" -links 1 ! -name "*[!${SAFE_NAME_CHARS}]*" \
      ${loose_size_args[@]+"${loose_size_args[@]}"} \
      "${LOOSE_AGE_ARGS[@]}" 2>/dev/null); then
      unknown=$((unknown + 1))
      log "UNKNOWN (scan failed) $TMPDIR_ROOT: loose files not examined"
    else
      loose_files_seen=0
      while IFS= read -r loose_file; do
        [ -n "$loose_file" ] || continue
        loose_name=${loose_file##*/}
        case "$loose_name" in
          '' | *[!${SAFE_NAME_CHARS}]*) continue ;;
        esac
        [ "$loose_file" = "${TMPDIR_ROOT%/}/${loose_name}" ] || continue
        if run_tree_kept_name "$loose_name"; then continue; fi
        loose_files_seen=$((loose_files_seen + 1))
        # A file backing an attached disk image or loop device is held in the kernel, where
        # lsof cannot see it, so it reads as idle. Image formats are never removed here.
        case "$loose_name" in
          *.dmg | *.img | *.iso | *.raw | *.sparseimage | *.vmdk | *.qcow2 | *.vhd | *.vhdx)
            kept=$((kept + 1))
            log "KEEP  (disk image)     $loose_file"
            continue
            ;;
        esac
        sweep_loose_file "$loose_file"
      done <<EOF
$loose_files
EOF
      log "loose files: ${loose_files_seen} idle for ${RUN_TREE_MIN_AGE_HOURS} h and at least ${LOOSE_FILE_MIN_MB} MB examined"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 2b. Per-run Go and golangci-lint caches under the temp root, recognised by marker.
#
# Agent runs point GOCACHE (and golangci-lint's cache) at a fresh directory under the temp
# root, and each fills to 6-12 GB. On 2026-09-30 the host reached 100% again with 75 GB of
# them. The name patterns in (2) never match `daily-ai-engineer-gocache-*`, and
# `-mtime +3` (whole days, so four in practice) keeps every other one for days while lanes
# create several a day. So they are recognised by what they ARE -- the README each tool
# writes into its cache dir -- whatever the directory is called, and are reclaimed once
# nothing has been written to them for RUN_CACHE_IDLE_HOURS. Every guard in
# sweep_candidate still applies, and a cache is regenerable: removing one costs a rebuild.
#
# The idle rule alone leaves one gap. A lane that REUSES a single such cache every hour is never
# idle, so it was kept forever with no size and no budget: /private/tmp/go-cache-codex grew from
# 21 GB to 36 GB in five hours on 2026-10-04 (monorepo#3831). A Go build cache that is still
# being written to is therefore held to cache_budget_gb, like the default GOCACHE in (1) and the
# fallback module cache in (2c): within it the cache is kept and its size logged, over it the
# cache is emptied -- unless a live process holds it open, now or at removal time. A recent
# golangci-lint cache is not budgeted here: cache_budget_gb is sized for a Go build cache, and
# the lint budget belongs to (3).
# ---------------------------------------------------------------------------

# run_cache_idle <dir> succeeds (0) when nothing anywhere in the cache has changed within
# RUN_CACHE_IDLE_HOURS, and returns 1 when something has. The whole tree is scanned: Go overwrites
# an entry in place and refreshes its mtime on a cache hit without moving the fan-out dir's mtime,
# and a fuzz corpus entry (fuzz/<import-path>/<target>/<hash>) sits deeper still, so no fixed
# depth sees every write. The scan stops at the first recent node (-quit), so a busy cache costs
# little. A scan that fails before deciding returns 2: that cache was not examined.
run_cache_idle() {
  local recent
  recent=$(find "$1" -mmin "-$((RUN_CACHE_IDLE_HOURS * 60))" -print -quit 2>/dev/null) ||
    return 2
  [ -z "$recent" ]
}

# run_cache_hold <dir> [late] prints why a marked cache must be kept, and nothing when it may go.
# `late` (the removal-time recheck) reads a fresh process table instead of the startup one.
#   recent   written within RUN_CACHE_IDLE_HOURS
#   unknown  the recency scan failed
#   linting  a golangci-lint cache while a golangci-lint runs, or the process table cannot say.
#            A linter can sit between two cache reads with no file open, so the lsof probes
#            cannot see it -- the same rule reclaim_lint_cache applies to the configured cache.
run_cache_hold() {
  local tree=$1 when=${2:-early} rc oldest table kind
  if run_cache_idle "$tree"; then rc=0; else rc=$?; fi
  case "$rc" in
    0) ;;
    1) printf recent; return 0 ;;
    *) printf unknown; return 0 ;;
  esac
  # The kind is read again through the same bounded, typed reader: a README that can no longer be
  # read, or no longer carries a marker, is a changed tree and is kept.
  if ! kind=$(run_cache_kind "$tree") || [ "$kind" = none ]; then
    printf unknown
    return 0
  fi
  if [ "$kind" = lint ]; then
    if [ "$when" = late ]; then
      # The startup snapshot is minutes old by removal time; a linter started since then is
      # only in a fresh table (the same late read reclaim_lint_cache makes).
      # A table that cannot be read or parsed is `unknown`; only a proven process is `linting`.
      if ! table=$(read_process_table) || ! oldest=$(oldest_in_table "$table" golangci-lint); then
        printf unknown
      elif [ "$oldest" != -1 ]; then
        printf linting
      fi
    elif ! oldest=$(oldest_process_secs golangci-lint); then
      printf unknown
    elif [ "$oldest" != -1 ]; then
      printf linting
    fi
  fi
  return 0
}

# lint_cache_dir prints the cache dir golangci-lint would use, resolved the way it does
# (internal/go/cache.DefaultDir): GOLANGCI_LINT_CACHE when set, which golangci-lint only
# honours as an absolute path, else os.UserCacheDir()/golangci-lint -- ~/Library/Caches on
# macOS, ${XDG_CACHE_HOME:-~/.cache} elsewhere. Returns 1 when golangci-lint would run
# with no cache at all ("off", a relative path, no home), so there is nothing to reclaim.
lint_cache_dir() {
  local base
  if [ -n "${GOLANGCI_LINT_CACHE:-}" ]; then
    case "$GOLANGCI_LINT_CACHE" in
      /*) printf '%s' "$GOLANGCI_LINT_CACHE" ;;
      *) return 1 ;;
    esac
    return 0
  fi
  case "$(uname -s 2>/dev/null)" in
    Darwin) base=${HOME:+${HOME}/Library/Caches} ;;
    *) base=${XDG_CACHE_HOME:-${HOME:+${HOME}/.cache}} ;;
  esac
  case "$base" in
    /*) printf '%s/golangci-lint' "$base" ;;
    *) return 1 ;;
  esac
}

# The Go build cache and the golangci-lint cache (its override, or the default it resolves to)
# are budget-managed by (1) and (3): a configured cache within its budget is kept on purpose,
# so this sweep must not reap it for idleness. Compared on resolved paths, like every other tree
# test here.
# go_default_cache_dir prints the build cache path go uses when GOCACHE is unset
# (os.UserCacheDir()/go-build): ~/Library/Caches on macOS, ${XDG_CACHE_HOME:-~/.cache} elsewhere.
# XDG_CACHE_HOME may point at the temp root, so this default is excluded too, whatever GOCACHE says.
go_default_cache_dir() {
  local base
  case "$(uname -s 2>/dev/null)" in
    Darwin) base=${HOME:+${HOME}/Library/Caches} ;;
    *) base=${XDG_CACHE_HOME:-${HOME:+${HOME}/.cache}} ;;
  esac
  case "$base" in
    /*) printf '%s/go-build' "$base" ;;
  esac
}

configured_caches=''
# Without the configured Go cache's path the exclusion is incomplete, so a read that fails or
# yields something other than `off` or an absolute path skips the marker sweep as UNKNOWN rather
# than risk reaping the budget-managed cache for idleness. With no go binary at all, the setting
# is read where go itself would read it: the GOCACHE variable, else a GOCACHE= line in the go env
# file (`go env -w`; $GOENV, or its default under the user config dir). A missing or `off` env
# file means GOCACHE is at Go's default in the user cache dir, never the temp root; an env file
# that exists but cannot be read is UNKNOWN.
configured_gocache=''
goenv_caches=''
run_caches_readable=0
if [ -z "${go_bin:-}" ]; then
  configured_gocache=${GOCACHE:-}
  run_caches_readable=1
  if [ -z "$configured_gocache" ]; then
    goenv_file=${GOENV:-}
    if [ -z "$goenv_file" ]; then
      case "$(uname -s 2>/dev/null)" in
        Darwin) goenv_file=${HOME:+${HOME}/Library/Application Support/go/env} ;;
        *) goenv_file=${XDG_CONFIG_HOME:-${HOME:+${HOME}/.config}}/go/env ;;
      esac
    fi
    if [ -n "$goenv_file" ] && [ "$goenv_file" != off ] && [ "${goenv_file#/}" = "$goenv_file" ]; then
      # Relative GOENV resolves against whatever directory go runs in, so it cannot be read here.
      run_caches_readable=0
      unknown=$((unknown + 1))
      log "UNKNOWN (GOENV '$goenv_file' is not absolute) $TMPDIR_ROOT: per-run caches not examined"
    elif [ "$goenv_file" != off ] && [ ! -e "$goenv_file" ]; then
      # Absent only if the nearest existing ancestor could be searched; otherwise the file may
      # exist behind it, so the setting is unknown.
      goenv_probe=${goenv_file%/*}
      while [ -n "$goenv_probe" ] && [ ! -e "$goenv_probe" ]; do goenv_probe=${goenv_probe%/*}; done
      if [ -n "$goenv_probe" ] && { [ ! -d "$goenv_probe" ] || [ ! -x "$goenv_probe" ]; }; then
        run_caches_readable=0
        unknown=$((unknown + 1))
        log "UNKNOWN (go env file uninspectable) $TMPDIR_ROOT: per-run caches not examined"
      fi
    elif [ "$goenv_file" != off ]; then
      # Every GOCACHE= line is excluded, not just the one go would pick (the last): excluding more
      # only keeps more, so duplicate assignments cannot leave the effective cache unprotected.
      if goenv_line=$(grep '^GOCACHE=' -- "$goenv_file" 2>/dev/null); then
        goenv_caches=$(printf '%s\n' "$goenv_line" | sed 's/^GOCACHE=//')
      elif [ $? -ne 1 ]; then
        run_caches_readable=0
        unknown=$((unknown + 1))
        log "UNKNOWN (go env file unreadable) $TMPDIR_ROOT: per-run caches not examined"
      fi
    fi
  fi
elif ! configured_gocache=$("$go_bin" env GOCACHE 2>/dev/null); then
  unknown=$((unknown + 1))
  log "UNKNOWN (go env GOCACHE failed) $TMPDIR_ROOT: per-run caches not examined"
else
  case "$configured_gocache" in
    off | /?*) run_caches_readable=1 ;;
    *)
      unknown=$((unknown + 1))
      log "UNKNOWN (go env GOCACHE gave '$configured_gocache') $TMPDIR_ROOT: per-run caches not examined"
      ;;
  esac
fi
while IFS= read -r configured; do
  case "$configured" in
    /*) ;;
    *) continue ;;
  esac
  configured=$(cd -- "$configured" 2>/dev/null && pwd -P) || continue
  [ -n "$configured" ] && configured_caches="${configured_caches}${configured}"$'\n'
done <<EOF
$configured_gocache
$(go_default_cache_dir)
$(lint_cache_dir)
$goenv_caches
EOF

# count_listed <root> <find-args...>: prints how many entries `find -H <root> <find-args...>` lists,
# counted by their NUL terminators so a newline in a name cannot change the count. Fails on a
# failed scan, so a caller never logs a count it did not take.
count_listed() {
  local root=$1 listed
  shift
  listed=$(find -H "$root" "$@" -print0 2>/dev/null | tr -dc '\000' | wc -c | tr -d ' ') || return 1
  printf '%s' "${listed:-0}"
}

# log_unsafe_skipped <label> <listed> <kept>: says how many listed directories were never considered
# because a name on their path is outside the safe set, so none is a silent leftover.
log_unsafe_skipped() {
  [ "$2" -gt "$3" ] 2>/dev/null || return 0
  log "$1: $(($2 - $3)) never considered for a name outside the safe set"
}

run_cache_trees=''
if [ "$run_caches_readable" -eq 1 ] && [ -d "$TMPDIR_ROOT" ]; then
  # Read the listing on its own, so a failed scan is seen: inside a heredoc substitution its
  # status is lost, and a partial listing would end in a clean-looking summary.
  # -H follows the root itself when it is a symlink (/tmp on macOS); without it find lists
  # nothing and reports success.
  # Only safe names are listed (monorepo#4287): this listing is read a line at a time, and a newline
  # in a name would split it into two paths, the second relative to the working directory, where a
  # marked idle cache could then be removed although it is outside every root this sweep may touch.
  # Each line must also be exactly <root>/<safe name>, so nothing but such a path is a candidate.
  if ! run_cache_listing=$(find -H "$TMPDIR_ROOT" -mindepth 1 -maxdepth 1 -type d \
    ! -name "*[!${SAFE_NAME_CHARS}]*" 2>/dev/null); then
    unknown=$((unknown + 1))
    log "UNKNOWN (scan failed) $TMPDIR_ROOT: per-run caches not examined"
  else
    run_cache_kept=0
    while IFS= read -r tree; do
      [ -n "$tree" ] || continue
      run_cache_name=${tree##*/}
      case "$run_cache_name" in
        '' | *[!${SAFE_NAME_CHARS}]*) continue ;;
      esac
      [ "$tree" = "${TMPDIR_ROOT%/}/${run_cache_name}" ] || continue
      run_cache_trees="${run_cache_trees}${tree}"$'\n'
      run_cache_kept=$((run_cache_kept + 1))
    done <<EOF
$run_cache_listing
EOF
    if run_cache_listed=$(count_listed "$TMPDIR_ROOT" -mindepth 1 -maxdepth 1 -type d); then
      log_unsafe_skipped 'per-run caches' "$run_cache_listed" "$run_cache_kept"
    fi
  fi
fi
# Claude Code gives each session a scratchpad at <root>/claude-<uid>/<project>/<session>/scratchpad,
# and a run that sets GOCACHE there leaves a 3-6 GB cache one level below it, four levels deeper
# than the listing above reaches. On 2026-10-02 two of them held 8.9 GB that this sweep never saw.
# Only that exact depth under a claude-* root is listed; every marker and liveness guard still applies.
# Only safe names are listed, as for the temp root, and each line must be
# <session root>/<project>/<session>/scratchpad/<name> with every part safe: a newline in a directory
# ABOVE the cache splits the line too, and the cache's own name would not show it (monorepo#4287).
scratch_cache_trees=''
if [ -n "$run_cache_trees" ]; then
  scratch_listed=0
  scratch_kept=0
  scratch_counted=1
  while IFS= read -r session_root; do
    case "${session_root##*/}" in
      claude-*) ;;
      *) continue ;;
    esac
    [ -L "$session_root" ] && continue
    if ! nested=$(find "$session_root" -mindepth 4 -maxdepth 4 -type d \
      -path "${session_root}/*/*/scratchpad/*" ! -name "*[!${SAFE_NAME_CHARS}]*" 2>/dev/null); then
      unknown=$((unknown + 1))
      log "UNKNOWN (scan failed) $session_root: session scratchpad caches not examined"
      continue
    fi
    while IFS= read -r scratch_tree; do
      [ -n "$scratch_tree" ] || continue
      case "$scratch_tree" in
        "${session_root}"/*) scratch_rel=${scratch_tree#"${session_root}"/} ;;
        *) continue ;;
      esac
      case "$scratch_rel" in
        */*/*/*/* | *[!/${SAFE_NAME_CHARS}]*) continue ;;
        ?*/?*/scratchpad/?*) ;;
        *) continue ;;
      esac
      scratch_cache_trees="${scratch_cache_trees}${scratch_tree}"$'\n'
      scratch_kept=$((scratch_kept + 1))
    done <<EOF
$nested
EOF
    if session_listed=$(count_listed "$session_root" -mindepth 4 -maxdepth 4 -type d \
      -path "${session_root}/*/*/scratchpad/*"); then
      scratch_listed=$((scratch_listed + session_listed))
    else
      scratch_counted=0
    fi
  done <<EOF
$run_cache_trees
EOF
  if [ "$scratch_counted" -eq 1 ]; then
    log_unsafe_skipped 'session scratchpad caches' "$scratch_listed" "$scratch_kept"
  fi
  run_cache_trees="${run_cache_trees}"$'\n'"${scratch_cache_trees}"
fi
# The Codex desktop app gives each task a directory <CODEX_HOME>/worktrees/<id>/ and puts the task's
# git worktree one level below it (<id>/monorepo). A run that points GOCACHE beside its worktree leaves
# the cache one level below <id> as well: outside the temp root, and outside the Codex sweep, which
# removes registered worktrees only. On 2026-10-16 one such cache held 5.1 GB, unwritten since July
# (monorepo#4248). So each <id>'s children are listed too. A child holding a `.git` entry is a worktree
# and never a candidate; when the `gitdir:` its `.git` file names is gone it is reported by path and
# still never removed, because git can no longer salvage anything uncommitted in it. A task dir that is
# itself a checkout holds repository content, so its children are skipped. Every other child goes
# through the marker, idle and liveness rules below -- with the host-wide open-file snapshot, because
# this root is not under the temp root.
codex_worktree_root=${BUILD_CACHE_RECLAIM_CODEX_WORKTREES:-${CODEX_HOME:-${HOME:-}/.codex}/worktrees}

# codex_worktree_report <dir> keeps a Codex task's worktree, and reports one whose git registration
# is gone. It never removes anything. A `.git` directory is a repository of its own: kept silently.
# A `.git` symlink that points nowhere is a git link that dangles, like a `gitdir:` file naming a
# missing directory, so it is reported the same way.
codex_worktree_report() {
  local wt=$1 link='' gitdir wt_mb
  if [ -L "${wt}/.git" ] && [ ! -e "${wt}/.git" ]; then
    wt_mb=$(size_mb "$wt") || wt_mb='?'
    kept=$((kept + 1))
    log "ORPHAN (git link dangles; never removed) ${wt_mb} MB  $wt"
    return 0
  fi
  [ -f "${wt}/.git" ] || return 0
  { IFS= read -r link || [ -n "$link" ]; } 2>/dev/null <"${wt}/.git"
  case "$link" in
    'gitdir: '?*) gitdir=${link#gitdir: } ;;
    *)
      unknown=$((unknown + 1))
      log "UNKNOWN (worktree link unreadable, never removed) $wt"
      return 0
      ;;
  esac
  case "$gitdir" in
    /*) ;;
    *) gitdir="${wt}/${gitdir}" ;;
  esac
  [ -e "$gitdir" ] && return 0
  wt_mb=$(size_mb "$wt") || wt_mb='?'
  kept=$((kept + 1))
  log "ORPHAN (git registration gone; never removed) ${wt_mb} MB  $wt"
}

codex_cache_trees=''
case "$codex_worktree_root" in
  off | /*) ;;
  *)
    unknown=$((unknown + 1))
    log "UNKNOWN (Codex worktree root '$codex_worktree_root' is not absolute): Codex worktree caches not examined"
    codex_worktree_root=off
    ;;
esac
if [ "$run_caches_readable" -eq 1 ] && [ "$codex_worktree_root" != off ] && [ -d "$codex_worktree_root" ]; then
  # Read on its own, like the temp-root listing: a failed or partial scan must be seen, so a task dir
  # that cannot be listed makes the whole root UNKNOWN rather than a sweep of whatever was readable.
  # Only safe names are listed, as for the temp root's run trees: the listing is read a line at a
  # time, and a newline in a name would split it into two paths, the second relative to the working
  # directory. Each line must also be <root>/<id>/<name> with both parts safe, so a task dir whose
  # own name carries a newline cannot produce a candidate either.
  if ! codex_children=$(find -H "$codex_worktree_root" -mindepth 2 -maxdepth 2 -type d \
    ! -name "*[!${SAFE_NAME_CHARS}]*" 2>/dev/null); then
    unknown=$((unknown + 1))
    log "UNKNOWN (scan failed) $codex_worktree_root: Codex worktree caches not examined"
  else
    while IFS= read -r child; do
      [ -n "$child" ] || continue
      case "$child" in
        "${codex_worktree_root%/}"/*) codex_rel=${child#"${codex_worktree_root%/}"/} ;;
        *) continue ;;
      esac
      codex_rel=${codex_rel#/}
      case "$codex_rel" in
        */*/* | /* | */ | *[!/${SAFE_NAME_CHARS}]*) continue ;;
        ?*/?*) ;;
        *) continue ;;
      esac
      [ -L "$child" ] && continue
      # A `.git` symlink to nothing still marks a checkout: `-e` follows the link, so ask `-L` too.
      if [ -e "${child%/*}/.git" ] || [ -L "${child%/*}/.git" ]; then
        continue
      fi
      if [ -e "${child}/.git" ] || [ -L "${child}/.git" ]; then
        codex_worktree_report "$child"
        continue
      fi
      codex_cache_trees="${codex_cache_trees}${child}"$'\n'
    done <<EOF
$codex_children
EOF
    # Said, so a directory that is never reaped for its name is not a silent leftover.
    if codex_unsafe=$(find -H "$codex_worktree_root" -mindepth 1 -maxdepth 2 -type d \
      -name "*[!${SAFE_NAME_CHARS}]*" -print0 2>/dev/null |
      tr -dc '\000' | wc -c | tr -d ' ') && [ "${codex_unsafe:-0}" != 0 ]; then
      log "Codex worktree caches: ${codex_unsafe} never considered for a name outside the safe set"
    fi
  fi
fi
[ -z "$codex_cache_trees" ] || run_cache_trees="${run_cache_trees}"$'\n'"${codex_cache_trees}"
if [ -n "$run_cache_trees" ]; then
  while IFS= read -r tree; do
    [ -n "$tree" ] || continue
    # A symlink could make the marker check and the removal act on another tree.
    [ -L "$tree" ] && continue
    # The status is read in the else branch: `if ! f` would turn f's 2 into a 0.
    if is_run_cache "$tree"; then :; else
      marker_rc=$?
      if [ "$marker_rc" -eq 2 ]; then
        unknown=$((unknown + 1))
        log "UNKNOWN (marker unreadable, cache not examined) $tree"
      fi
      continue
    fi
    canon=$(cd -- "$tree" 2>/dev/null && pwd -P) || canon=''
    case $'\n'"$configured_caches" in
      *$'\n'"$canon"$'\n'*)
        [ -n "$canon" ] && continue
        ;;
    esac
    # The narrowed snapshot sees only the temp root, so a Codex-root cache is asked about host-wide.
    # Decided by exact membership in that listing, never by a path prefix a spelling could miss.
    cache_scope=temp-root
    case $'\n'"$codex_cache_trees" in
      *$'\n'"$tree"$'\n'*) cache_scope=host ;;
    esac
    hold=$(run_cache_hold "$tree")
    case "$hold" in
      '') sweep_candidate "$tree" "$cache_scope" run-cache ;;
      recent)
        # A cache in use between runs: budgeted when it is a Go build cache (monorepo#3831).
        # The kind comes from the same bounded reader; anything but a readable Go marker keeps
        # the old answer, so a lint cache is kept for being recent exactly as before.
        kind=$(run_cache_kind "$tree") || kind=''
        if [ "$kind" != go ]; then
          kept=$((kept + 1))
          log "KEEP  (written within ${RUN_CACHE_IDLE_HOURS}h) $tree"
        elif ! cache_mb=$(size_mb "$tree"); then
          unknown=$((unknown + 1))
          log "UNKNOWN (unmeasurable) $tree"
        elif [ "$cache_mb" -le "$((CACHE_BUDGET_GB * 1024))" ]; then
          kept=$((kept + 1))
          log "KEEP  (written within ${RUN_CACHE_IDLE_HOURS}h) ${cache_mb} MB, budget $((CACHE_BUDGET_GB * 1024)) MB  $tree"
        else
          log "per-run GOCACHE ${tree} = ${cache_mb} MB (budget $((CACHE_BUDGET_GB * 1024)) MB), over budget while written within ${RUN_CACHE_IDLE_HOURS}h"
          sweep_candidate "$tree" "$cache_scope" budget-cache "$cache_mb"
        fi
        ;;
      linting)
        kept=$((kept + 1))
        log "KEEP  (golangci-lint running or unknown) $tree"
        ;;
      *)
        unknown=$((unknown + 1))
        log "UNKNOWN (scan failed, cache not examined) $tree"
        ;;
    esac
  done <<EOF
$run_cache_trees
EOF
fi

# ---------------------------------------------------------------------------
# 2c. Per-lane fallback module caches under the temp root, budgeted like GOMODCACHE.
#
# A runtime whose sandbox cannot write the default caches points GOMODCACHE at
# <temp root>/go-mod-<lane> (git-and-worktrees guide). Nothing owned that cache: (1) budgets
# only the GOMODCACHE this run's own `go env` reports, and a module cache carries no README,
# so the marker sweep in (2b) never selects it. It could grow without bound (monorepo#3710).
#
# It is BUDGETED, not aged. A lane keeps one module cache and reads it far more often than
# it writes to it, so an idle rule would empty a warm cache between every two runs and each
# run would download its modules again. Over cache_budget_gb it goes through sweep_candidate,
# with every guard that applies to a tree: the caller's own tree, the liveness snapshot, the
# late re-probe, and the read-only files a module cache is made of. It is also kept while any Go
# toolchain process runs, asked at the start and again at removal time (monorepo#3819).
#
# Recognised by name AND shape: a direct child of the temp root named go-mod-* that holds
# cache/download, which the go command creates in every module cache it downloads into.
# Anything else called go-mod-* is not positively a module cache and is KEPT.
# ---------------------------------------------------------------------------

# is_module_cache <dir> returns 0 when <dir> is laid out like a Go module cache, 1 when it is
# not, and 2 when it could not be inspected. Symlinks do not count: the measurement and the
# removal must act on this tree and no other.
is_module_cache() {
  local dir=$1
  # A directory this run cannot list or search hides its layout: "not examined", never "not one".
  if [ ! -r "$dir" ] || [ ! -x "$dir" ]; then
    return 2
  fi
  if [ ! -d "${dir}/cache" ] || [ -L "${dir}/cache" ]; then
    return 1
  fi
  if [ ! -r "${dir}/cache" ] || [ ! -x "${dir}/cache" ]; then
    return 2
  fi
  if [ ! -d "${dir}/cache/download" ] || [ -L "${dir}/cache/download" ]; then
    return 1
  fi
  return 0
}

# reclaim_fallback_modcache <dir> keeps one fallback module cache within the budget.
reclaim_fallback_modcache() {
  local tree=$1 label='fallback GOMODCACHE' shape_rc canon cache_mb budget_mb
  # The status is read in the else branch: `if ! f` would turn f's 2 into a 0.
  if is_module_cache "$tree"; then :; else
    shape_rc=$?
    if [ "$shape_rc" -eq 2 ]; then
      unknown=$((unknown + 1))
      log "UNKNOWN (unreadable, module cache not examined) $tree"
    fi
    return 0
  fi
  canon=$(cd -- "$tree" 2>/dev/null && pwd -P) || canon=''
  if [ -z "$canon" ]; then
    unknown=$((unknown + 1))
    log "UNKNOWN (unresolvable, module cache not examined) $tree"
    return 0
  fi
  # (1) has already decided the GOMODCACHE this run's go reports.
  case $'\n'"$BUDGETED_CACHES" in
    *$'\n'"$canon"$'\n'*) return 0 ;;
  esac
  if ! cache_mb=$(size_mb "$tree"); then
    unknown=$((unknown + 1))
    log "UNKNOWN (unmeasurable) $tree"
    return 0
  fi
  budget_mb=$((CACHE_BUDGET_GB * 1024))
  log "${label} ${tree} = ${cache_mb} MB (budget ${budget_mb} MB)"
  if [ "$cache_mb" -le "$budget_mb" ]; then
    log "${label} within budget — keeping (a warm cache is worth more than the space)"
    return 0
  fi
  # A Go build holds no file open in its module cache between two compile steps, so the open-file
  # checks alone can call a cache idle in the middle of a build that then fails (monorepo#3819).
  # While any toolchain process runs, or the process table cannot say, the cache is kept: the rule
  # reclaim_lint_cache applies to a running linter. Asked before the mode branch, so the dry-run
  # projection matches apply; sweep_candidate asks again, fresh, just before removal.
  case "$(fallback_modcache_hold)" in
    '') ;;
    running)
      kept=$((kept + 1))
      log "KEEP  (go running)    $tree"
      return 0
      ;;
    *)
      unknown=$((unknown + 1))
      log "UNKNOWN (process table unreadable, module cache not examined) $tree"
      return 0
      ;;
  esac
  sweep_candidate "$tree" temp-root modcache
}

# fallback_modcache_hold [late] prints why a fallback module cache over its budget must be kept,
# and nothing when it may go: `running` while a Go toolchain process runs, `unknown` when the
# process table cannot say. `late` reads a fresh table instead of the startup one.
fallback_modcache_hold() {
  local table oldest
  if [ "${1:-}" = late ]; then
    if ! table=$(read_process_table) || ! oldest=$(oldest_in_table "$table" "${GO_TOOLCHAIN_NAMES[@]}"); then
      printf unknown
      return 0
    fi
  elif ! oldest=$(oldest_process_secs "${GO_TOOLCHAIN_NAMES[@]}"); then
    printf unknown
    return 0
  fi
  case "$oldest" in
    -1) ;;
    '' | *[!0-9]*) printf unknown ;;
    *) printf running ;;
  esac
}

if [ -d "$TMPDIR_ROOT" ]; then
  # Listed on its own, so a failed scan is seen (see the marker sweep above). -H follows the
  # root itself when it is a symlink; a symlinked CHILD is not `-type d` and is never listed.
  # Only safe names, and only a whole <root>/<name> line, as in the marker sweep (monorepo#4287).
  if ! fallback_modcaches=$(find -H "$TMPDIR_ROOT" -mindepth 1 -maxdepth 1 -type d \
    -name 'go-mod-*' ! -name "*[!${SAFE_NAME_CHARS}]*" 2>/dev/null); then
    fallback_modcaches=''
    unknown=$((unknown + 1))
    log "UNKNOWN (scan failed) $TMPDIR_ROOT: fallback module caches not examined"
  fi
  while IFS= read -r tree; do
    [ -n "$tree" ] || continue
    [ "$tree" = "${TMPDIR_ROOT%/}/${tree##*/}" ] || continue
    reclaim_fallback_modcache "$tree"
  done <<EOF
$fallback_modcaches
EOF
fi

# ---------------------------------------------------------------------------
# 3. golangci-lint cache, emptied only when it exceeds its own budget.
#
# golangci-lint keeps a content-addressed cache of its own, built from a copy of Go's
# build cache, and nothing here bounded it: 3.3 GB when the host filled. The binary is
# usually NOT on PATH on the host (it runs via `go run` or in containers), so this cannot
# lean on `golangci-lint cache clean` the way the Go caches lean on `go clean`.
# ---------------------------------------------------------------------------

# reclaim_lint_cache follows reclaim_go_cache's rules -- budget first, then liveness,
# with every "I could not tell" keeping the cache -- plus two of its own:
#   * the directory must carry golangci-lint's README marker. The override is a free-form
#     path, and this empties whatever it names; the marker is what proves it names a
#     golangci-lint cache rather than, say, a home directory.
#   * a running golangci-lint keeps it. The open-file check alone cannot see a linter
#     between two cache reads, and emptying the cache under it costs that run its results.
# The README itself is kept, so the directory still identifies itself on the next sweep.
reclaim_lint_cache() {
  local label=GOLANGCI_LINT_CACHE dir canon cache_mb budget_mb oldest fresh leftover after_mb

  if ! dir=$(lint_cache_dir); then
    log "${label} disabled or not an absolute path — nothing to reclaim"
    return 0
  fi
  if [ ! -d "$dir" ]; then
    log "${label} ${dir} absent — nothing to do"
    return 0
  fi
  # Work on the PHYSICAL path: lsof reports physical paths, and `find` does not descend
  # through a symlinked starting point, so the removal below would silently do nothing.
  canon=$(cd -- "$dir" 2>/dev/null && pwd -P) || canon=''
  if [ -z "$canon" ]; then
    log "${label} ${dir} cannot be resolved — keeping"
    return 0
  fi
  if ! grep -qF -- "$LINT_CACHE_MARKER" "${canon}/README" 2>/dev/null; then
    log "${label} ${canon} carries no golangci-lint README marker — keeping"
    return 0
  fi

  if ! cache_mb=$(size_mb "$canon"); then
    log "${label} size unmeasurable — keeping"
    return 0
  fi
  budget_mb=$((LINT_BUDGET_GB * 1024))
  log "${label} ${canon} = ${cache_mb} MB (budget ${budget_mb} MB)"
  if [ "$cache_mb" -le "$budget_mb" ]; then
    log "${label} within budget — keeping (a warm cache is worth more than the space)"
    return 0
  fi

  # Liveness, checked BEFORE the mode branch so the dry-run projection matches apply.
  if ! oldest=$(oldest_process_secs golangci-lint); then
    log "${label} cannot tell whether golangci-lint is running — keeping"
    return 0
  fi
  if [ "$oldest" != -1 ]; then
    log "${label} golangci-lint process running — keeping"
    return 0
  fi
  if dir_in_use "$canon"; then
    log "${label} ${canon} in use by a live process — keeping"
    return 0
  fi

  if [ "$MODE" != apply ]; then
    reclaimed_mb=$((reclaimed_mb + cache_mb))
    log "${label} would be cleaned (over budget), ~${cache_mb} MB"
    return 0
  fi

  # Both answers above come from snapshots taken at the start of the run, before the Go
  # caches and the per-run trees were measured, and `du` over one multi-gigabyte cache
  # alone takes minutes -- ample time for a lint run to start. Ask again, fresh,
  # immediately before emptying: the same late re-check the tree sweep makes.
  if ! fresh=$(read_process_table) || ! oldest=$(oldest_in_table "$fresh" golangci-lint) ||
    [ "$oldest" != -1 ]; then
    log "${label} golangci-lint running or unknown at removal time — keeping"
    return 0
  fi
  if ! still_idle "$canon"; then
    log "${label} ${canon} in use at removal time — keeping"
    return 0
  fi

  chmod -R u+w -- "$canon" 2>/dev/null || true
  find "$canon" -mindepth 1 -maxdepth 1 ! -name README -exec rm -rf -- {} + 2>/dev/null
  # Judge the result by what is LEFT, not by find's status: a partial removal still frees
  # space, and an unreadable leftover must not be reported as a clean sweep.
  if leftover=$(find "$canon" -mindepth 1 -maxdepth 1 ! -name README 2>/dev/null) &&
    [ -z "$leftover" ]; then
    reclaimed_mb=$((reclaimed_mb + cache_mb))
    log "${label} cleaned, reclaimed ~${cache_mb} MB"
  elif after_mb=$(size_mb "$canon") && [ "$after_mb" -lt "$cache_mb" ]; then
    reclaimed_mb=$((reclaimed_mb + cache_mb - after_mb))
    log "${label} clean INCOMPLETE, reclaimed ~$((cache_mb - after_mb)) MB"
  else
    log "${label} clean FAILED — keeping"
  fi
}

reclaim_lint_cache

# npm owns the opaque cache format and its deletion. Recognise only its known
# content/index pair, reject symlinks or foreign/special files, and ask npm to clean
# that identified cache. Its other cache-root children (notably _npx) are preserved.
npm_cache_shape() {
  local root=$1 hit
  [ ! -L "$root" ] && [ -d "$root" ] && [ ! -L "$root/_cacache" ] || return 1
  [ -r "$root/_cacache" ] && [ -x "$root/_cacache" ] || return 2
  [ -d "$root/_cacache/content-v2/sha512" ] && [ -d "$root/_cacache/index-v5" ] || return 1
  hit=$(find "$root/_cacache" -type l -print -quit 2>/dev/null) || return 2
  [ -z "$hit" ]
}
npm_process_idle() {
  local rows
  rows=$(ps -A -ww -o args= 2>/dev/null) && [ -n "$rows" ] || return 2
  # Node-based npm/npx and npm's own process titles both occur on supported hosts.
  printf '%s\n' "$rows" | awk '
    /^[[:space:]]*([^[:space:]]*\/)?(npm|npx)([[:space:]]|$)/ { held = 1 }
    /(^|\/)node([[:space:]]|$)/ && /(^|[[:space:]\/])(npm-cli|npx-cli)\.js([[:space:]]|$)/ { held = 1 }
    END { exit held }'
}
reclaim_npm_cache() {
  local root dir canon cache_mb after_mb fresh points rc
  [ -n "$NPM_BIN" ] && [ -n "$NPM_CACHE_ROOT" ] || return 0
  root=$NPM_CACHE_ROOT
  [ -e "$root/_cacache" ] || [ -L "$root/_cacache" ] || return 0
  npm_cache_shape "$root"
  rc=$?
  if [ "$rc" != 0 ]; then
    log 'NPM_CONTENT_CACHE layout unrecognised or unreadable — keeping'
    [ "$rc" != 2 ] || unknown=$((unknown + 1))
    return 0
  fi
  canon=$(cd -- "$root" 2>/dev/null && pwd -P) || return 0
  dir=$canon/_cacache
  tree_guard "$dir" "$MOUNT_POINTS" ''
  rc=$?
  if [ "$rc" != 0 ]; then
    log "NPM_CONTENT_CACHE ${TREE_GUARD_WHY} — keeping"
    [ "$rc" != 2 ] || unknown=$((unknown + 1))
    return 0
  fi
  if ! cache_mb=$(size_mb "$dir"); then
    log 'NPM_CONTENT_CACHE size unreadable — keeping'
    unknown=$((unknown + 1))
    return 0
  fi
  log "NPM_CONTENT_CACHE ${dir} = ${cache_mb} MB (budget $((NPM_BUDGET_GB * 1024)) MB)"
  if [ "$cache_mb" -le $((NPM_BUDGET_GB * 1024)) ]; then
    log 'NPM_CONTENT_CACHE within budget — keeping'
    return 0
  fi
  npm_process_idle
  rc=$?
  if [ "$rc" != 0 ] || dir_in_use "$dir"; then
    log 'NPM_CONTENT_CACHE npm/npx running or cache in use/unknown — keeping'
    [ "$rc" != 2 ] || unknown=$((unknown + 1))
    return 0
  fi
  if [ "$MODE" != apply ]; then
    reclaimed_mb=$((reclaimed_mb + cache_mb))
    log "NPM_CONTENT_CACHE would be cleaned (over budget), ~${cache_mb} MB"
    return 0
  fi
  # Rebind configuration, shape, owner/mount and holder evidence immediately before
  # mutation; a snapshot from the beginning of this potentially long sweep is stale.
  if ! fresh=$(npm_cache_root 2>/dev/null) || ! points=$(read_mount_points); then
    log 'NPM_CONTENT_CACHE configuration or mount recheck unreadable — keeping'
    unknown=$((unknown + 1))
    return 0
  fi
  if [ "$fresh" != "$root" ]; then
    log 'NPM_CONTENT_CACHE configuration changed — keeping'
    return 0
  fi
  npm_cache_shape "$root"
  rc=$?
  if [ "$rc" = 0 ]; then tree_guard "$dir" "$points" ''; rc=$?; fi
  if [ "$rc" = 0 ]; then npm_process_idle; rc=$?; fi
  if [ "$rc" != 0 ] || ! still_idle "$dir"; then
    log 'NPM_CONTENT_CACHE changed, active or unknown at clean time — keeping'
    [ "$rc" != 2 ] || unknown=$((unknown + 1))
    return 0
  fi
  rc=0
  npm_command --cache="$canon" cache clean --force >/dev/null 2>&1 || rc=$?
  if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then
    after_mb=0
  elif ! after_mb=$(size_mb "$dir"); then
    log 'NPM_CONTENT_CACHE post-clean size unreadable'
    unknown=$((unknown + 1))
    return 0
  fi
  if [ "$rc" -eq 0 ] && [ "$after_mb" -eq 0 ]; then
    reclaimed_mb=$((reclaimed_mb + cache_mb))
    log "NPM_CONTENT_CACHE cleaned, reclaimed ~${cache_mb} MB"
  else
    [ "$after_mb" -ge "$cache_mb" ] || reclaimed_mb=$((reclaimed_mb + cache_mb - after_mb))
    log 'NPM_CONTENT_CACHE clean incomplete — UNKNOWN'
    unknown=$((unknown + 1))
  fi
}
reclaim_npm_cache

# ---------------------------------------------------------------------------
# 4. Go's own orphaned work dirs under the per-user temp dir.
#
# The go command makes a `go-build<digits>` work dir (the linker a `go-link-<digits>` one)
# in the temp dir and deletes it when it exits normally. A go command that is KILLED -- a
# timeout, a cancelled agent run -- leaves it behind for good, and each one holds a whole
# build's objects and binaries: five of them, 0.9-4.75 GB each, held 15.7 GB when the
# host filled on 2026-09-29, with no Go process running.
#
# Matched by exact name shape AND an hours-scale age AND liveness, where liveness is both
# the open-file check and the toolchain check below.
# ---------------------------------------------------------------------------
# GO_TOOLCHAIN_NAMES is defined beside the process table above, because (2c) reads it too.

# GO_TOOLCHAIN_OLDEST is how long the longest-running toolchain process has run, in
# seconds: -1 when none is running, "unknown" when the process table cannot say.
GO_TOOLCHAIN_OLDEST=unknown
if oldest=$(oldest_process_secs "${GO_TOOLCHAIN_NAMES[@]}"); then
  case "$oldest" in
    -1) GO_TOOLCHAIN_OLDEST=-1 ;;
    '' | *[!0-9]*) ;;
    *) GO_TOOLCHAIN_OLDEST=$oldest ;;
  esac
fi

# go_toolchain_could_own reports whether a running toolchain process could own `tree`.
#
# A go command creates its work dir when it starts, so a dir last modified BEFORE every
# running toolchain process started cannot belong to any of them -- and that is the only
# case this lets through. Open files alone cannot make that call: a go command holds
# nothing under its work dir between build steps, so a live build can look idle to lsof.
#
# The table was read at the start of the run, which by now can be many minutes ago, so
# each process is aged to the present before comparing; otherwise a dir modified in that
# gap would read as older than a process that in fact predates it. The comparison runs in
# whole minutes with a margin of two, and every unknown keeps the tree.
go_toolchain_could_own() {
  local tree=$1 now age_s hit oldest=$GO_TOOLCHAIN_OLDEST epoch=$PS_EPOCH
  # The table with process ids, when it was read cleanly, also knows which go commands
  # are accounted for by a work dir of their own (below); it then decides instead.
  if [ "$GO_FREE_OK" -eq 1 ]; then
    oldest=$GO_FREE_OLDEST epoch=$GO_FREE_EPOCH
  fi
  [ "$oldest" != unknown ] || return 0
  [ "$oldest" -ge 0 ] || return 1
  now=$(date +%s 2>/dev/null) || return 0
  case "$now" in
    '' | *[!0-9]*) return 0 ;;
  esac
  age_s=$((oldest + now - epoch))
  hit=$(find "$tree" -maxdepth 0 -mmin "-$((age_s / 60 + 2))" 2>/dev/null) || return 0
  [ -n "$hit" ]
}

# The work dirs are swept from the per-user temp dir AND from the temp root: a lane that
# runs with TMPDIR=/private/tmp leaves its orphans there, where (2) deliberately leaves
# them to this step's toolchain check (a 2.3 GB one sat there on 2026-10-12, monorepo#4136).
# The second root is skipped when both spellings name one directory.
go_work_roots=("$GO_TMP_ROOT")
go_tmp_canon=$(cd -- "$GO_TMP_ROOT" 2>/dev/null && pwd -P) || go_tmp_canon=''
run_tmp_canon=$(cd -- "$TMPDIR_ROOT" 2>/dev/null && pwd -P) || run_tmp_canon=''
if [ -n "$run_tmp_canon" ] && [ "$run_tmp_canon" != "$go_tmp_canon" ]; then
  go_work_roots+=("$TMPDIR_ROOT")
fi
# The go command puts its work dirs under GOTMPDIR when that is set (monorepo#3698). It can
# come from the environment or from `go env -w`, which a scheduled run's environment does not
# show, so the go command itself is asked when the environment says nothing. The test seam
# BUILD_CACHE_RECLAIM_GOTMPDIR, when set (even empty), replaces both. GOTMPDIR is not this
# user's private dir, so it takes the shared temp root's stricter rule below. It is skipped
# when it names a root already swept.
if [ -n "${BUILD_CACHE_RECLAIM_GOTMPDIR+set}" ]; then
  go_gotmpdir=$BUILD_CACHE_RECLAIM_GOTMPDIR
else
  go_gotmpdir=${GOTMPDIR:-}
  if [ -z "$go_gotmpdir" ] && command -v go >/dev/null 2>&1; then
    # From / with the local toolchain, so a go.mod where this runs cannot make go fetch another.
    go_gotmpdir=$(cd / && GOTOOLCHAIN=local go env GOTMPDIR 2>/dev/null) || go_gotmpdir=''
  fi
fi
if [ -n "$go_gotmpdir" ]; then
  if go_gotmp_canon=$(cd -- "$go_gotmpdir" 2>/dev/null && pwd -P); then
    if [ "$go_gotmp_canon" != "$go_tmp_canon" ] && [ "$go_gotmp_canon" != "$run_tmp_canon" ]; then
      go_work_roots+=("$go_gotmpdir")
    fi
  else
    unknown=$((unknown + 1))
    log "UNKNOWN (GOTMPDIR is not a readable directory) $go_gotmpdir: Go work dirs there not examined"
  fi
fi

# One long-lived go command -- a `go run` dev server started days ago -- used to keep every
# orphan younger than itself (monorepo#3698). A go command whose own work dir can be named is
# accounted for: `go run` and `go test` run the binary they built from inside their work dir,
# so that binary's argv[0] is a path under `<root>/go-build<digits>/`, and its parent is the go
# command. One go command makes one work dir, so an accounted go command owns no other; it drops
# out of the age rule, and the dir it runs from stays held open by its binary, which the
# open-file check keeps. A repeat `go run` of unchanged code runs its binary from the build
# cache (`<cache>/<xx>/<hash>-d/<name>`, measured with go1.27); its own work dir stays EMPTY, so
# it too owns nothing that removal could cost. Every other toolchain process still counts.
# Residual, accepted: a process of this same user can name itself with such a path. That user
# can already delete these dirs directly, so it gains nothing it did not have.
#
# Two reads, taken together after the up-front table: pid/ppid/args to account go commands, and
# pid/etime/comm to age the rest by the same `comm` rule as the up-front table (argv[0] can be
# anything, so it never decides what is a toolchain process). GO_FREE_OK stays 0 -- the old rule
# alone -- unless both reads succeed and every line parses. GO_FREE_OLDEST is the longest-running
# unaccounted toolchain process (-1 when none), and GO_FREE_WHO names it for the KEEP output.
GO_FREE_OK=0 GO_FREE_OLDEST=unknown GO_FREE_EPOCH='' GO_FREE_WHO=''
go_free_read() {
  local args_table pid_table roots root canon accounted out
  # The up-front table failing means nothing can be ruled out; a later read never overrules it.
  [ "$PS_OK" -eq 1 ] || return 1
  GO_FREE_EPOCH=$(date +%s 2>/dev/null) || return 1
  case "$GO_FREE_EPOCH" in '' | *[!0-9]*) return 1 ;; esac
  args_table=$(ps -A -ww -o pid= -o ppid= -o args= 2>/dev/null) || return 1
  pid_table=$(ps -A -ww -o pid= -o etime= -o comm= 2>/dev/null) || return 1
  [ -n "$args_table" ] && [ -n "$pid_table" ] || return 1
  roots=''
  for root in "${go_work_roots[@]}"; do
    roots="$roots${root%/}"$'\n'
    canon=$(cd -- "$root" 2>/dev/null && pwd -P) && roots="$roots${canon%/}"$'\n'
  done
  # "<ppid>" for each process run from a work dir under a swept root; exit 1 on a line that
  # does not parse, so a table this cannot read accounts for nothing.
  accounted=$(printf '%s\n' "$args_table" | GO_FREE_ROOTS="$roots" awk '
    BEGIN { n = split(ENVIRON["GO_FREE_ROOTS"], r, "\n") }
    {
      if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || NF < 3) { bad = 1; next }
      exe = $3
      # A repeat `go run` of unchanged code runs the binary it cached under
      # GOCACHE/<xx>/<hash>-d/, and its own work dir stays empty: it owns no work dir.
      if (exe ~ /\/[0-9a-f][0-9a-f]\/[0-9a-f]+-d\/[^\/]+$/) { print $2; next }
      if (!match(exe, /\/go-build[0-9]+\/b[0-9]+\//)) next
      under = substr(exe, 1, RSTART - 1)
      for (i = 1; i <= n; i++) if (r[i] != "" && under == r[i]) { print $2; break }
    }
    END { if (bad) exit 1 }') || return 1
  # The longest-running toolchain process not accounted for: "<secs> <pid> <name>", or -1.
  out=$(printf '%s\n' "$pid_table" | GO_FREE_ACCOUNTED="$accounted" awk -v names="${GO_TOOLCHAIN_NAMES[*]}" '
    BEGIN {
      n = split(names, w, " "); for (i = 1; i <= n; i++) want[w[i]] = 1
      m = split(ENVIRON["GO_FREE_ACCOUNTED"], a, "\n"); for (i = 1; i <= m; i++) if (a[i] != "") skip[a[i]] = 1
      max = -1
    }
    {
      pid = $1; t = $2; name = $0
      sub(/^[ \t]*[^ \t]+[ \t]+[^ \t]+[ \t]*/, "", name); sub(/[ \t]+$/, "", name); sub(/.*\//, "", name)
      if (pid !~ /^[0-9]+$/ || name == "") { bad = 1; next }
      if (!(name in want) || (name == "go" && (pid in skip))) next
      d = 0
      if (t ~ /^[0-9]+-/) { d = substr(t, 1, index(t, "-") - 1); t = substr(t, index(t, "-") + 1) }
      secs = -1
      if (t ~ /^[0-9]+:[0-9]+:[0-9]+$/) { split(t, f, ":"); secs = d * 86400 + f[1] * 3600 + f[2] * 60 + f[3] }
      else if (t ~ /^[0-9]+:[0-9]+$/) { split(t, f, ":"); secs = d * 86400 + f[1] * 60 + f[2] }
      if (secs < 0) { bad = 1; next }
      if (secs > max) { max = secs; who = name " (pid " pid ")" }
    }
    END { if (bad) exit 1; print max, who }') || return 1
  GO_FREE_OLDEST=${out%% *}
  case "$GO_FREE_OLDEST" in -1) ;; '' | *[!0-9]*) return 1 ;; esac
  GO_FREE_WHO=${out#* }
  [ "$GO_FREE_OLDEST" = -1 ] && GO_FREE_WHO=''
  GO_FREE_OK=1
}
go_free_read || GO_FREE_OK=0
# go_blocker_said: the KEEP lines below say once which process holds the sweep back, and for
# how long, so a run can tell a live build from a forgotten `go run`.
go_blocker_said=0
say_go_blocker() {
  [ "$go_blocker_said" -eq 0 ] || return 0
  go_blocker_said=1
  if [ "$GO_FREE_OK" -eq 1 ] && [ -n "$GO_FREE_WHO" ]; then
    log "      Go work dirs younger than ${GO_FREE_WHO}, running $((GO_FREE_OLDEST / 3600))h, are kept while it runs"
  else
    log "      Go work dirs younger than the longest-running toolchain process are kept while it runs (its pid could not be read)"
  fi
}

# The temp root is shared with every user and every tool on the host, which the per-user
# temp dir is not. So work dirs are taken only when this user owns them, and under either
# root a tree that holds a mount point, or a socket, FIFO or device, is kept: tree_guard,
# for the reasons given in (2). A read that fails examines nothing.
go_work_uid=$(id -u 2>/dev/null) || go_work_uid=''
# GO_TOOL_RUNNING: 0 only when the process table was read and shows none of the tools a go
# command starts. The go command itself is left out: it is the parent, and the age rule
# already covers a live one.
GO_TOOL_RUNNING=1
if go_tool_oldest=$(oldest_process_secs compile link asm cgo vet) && [ "$go_tool_oldest" = -1 ]; then
  GO_TOOL_RUNNING=0
fi
for go_work_root in "${go_work_roots[@]}"; do
  [ "$CACHE_ONLY" -eq 0 ] || break
  [ -d "$go_work_root" ] || continue
  if [ -z "$go_work_uid" ]; then
    unknown=$((unknown + 1))
    log "UNKNOWN (own user id unreadable) $go_work_root: Go work dirs not examined"
    continue
  fi
  if ! go_work_trees=$(find -H "$go_work_root" -mindepth 1 -maxdepth 1 -type d \
    -user "$go_work_uid" ! -name "*[!${SAFE_NAME_CHARS}]*" \
    \( -name 'go-build[0-9]*' -o -name 'go-link-[0-9]*' \) \
    -mmin "+$((GO_TMP_MIN_AGE_HOURS * 60))" 2>/dev/null); then
    unknown=$((unknown + 1))
    log "UNKNOWN (scan failed) $go_work_root: Go work dirs not examined"
    continue
  fi
  while IFS= read -r tree; do
    [ -n "$tree" ] || continue
    # `find -name` cannot say "digits only", so check the suffix here. Only the exact shape
    # the go command creates is ever considered; `go-buildcache` or `go-build-x` are not it.
    name=${tree##*/}
    case "$name" in
      go-build*) suffix=${name#go-build} ;;
      go-link-*) suffix=${name#go-link-} ;;
      *) continue ;;
    esac
    case "$suffix" in
      '' | *[!0-9]*) continue ;;
    esac
    if go_toolchain_could_own "$tree"; then
      kept=$((kept + 1))
      say_go_blocker
      log "KEEP  (go running)    $tree"
      continue
    fi
    # Under the shared temp root one more case is closed. The age rule above assumes a
    # process that started after the dir was last modified cannot own it, which is false for
    # a go command that was KILLED: the compile, link and other tools it started are younger
    # than the work dir they are still writing into. Which dir such a tool belongs to cannot
    # be told from the process table, so while any of them runs -- or the table cannot say --
    # every work dir under this root is kept. The per-user temp dir keeps its existing rule.
    if [ "$go_work_root" != "$GO_TMP_ROOT" ] && [ "$GO_TOOL_RUNNING" -ne 0 ]; then
      kept=$((kept + 1))
      log "KEEP  (toolchain tool running) $tree"
      continue
    fi
    if [ "$MOUNTS_OK" -ne 1 ]; then
      unknown=$((unknown + 1))
      log "UNKNOWN (mount table unreadable, tree not examined) $tree"
      continue
    fi
    tree_guard "$tree" "$MOUNT_POINTS" ''
    case "$?" in
      0) ;;
      1)
        kept=$((kept + 1))
        log "KEEP  (${TREE_GUARD_WHY}) $tree"
        continue
        ;;
      *)
        unknown=$((unknown + 1))
        log "UNKNOWN (${TREE_GUARD_WHY}, tree not examined) $tree"
        continue
        ;;
    esac
    sweep_candidate "$tree" host go-work
  done <<EOF
$go_work_trees
EOF
done

# ---------------------------------------------------------------------------
# 4b. Abandoned browser test profiles under the per-user temp dir (monorepo#3883).
#
# go-rod, the browser driver the products' browser tests use, gives every browser it starts
# a fresh profile at <temp dir>/rod/user-data/<16 hex digits> (launcher.go: the default is
# filepath.Join(os.TempDir(), "rod", "user-data", utils.RandString(8)), and RandString
# hex-encodes that many random bytes). The profile is removed only when the test calls the
# launcher's Cleanup, so a suite that does not leaves one behind per browser: 3,069 of them
# held 30 GB on 2026-10-06 while every budgeted cache above read as within budget.
#
# Matched by that exact location and name shape AND an hours-scale age AND liveness, where
# liveness is the open-file check every sweep shares plus the command-line check below.
# ---------------------------------------------------------------------------
# BROWSER_ARGS holds every process's full command line, read ONCE. A browser is started
# with --user-data-dir=<its profile>, so a profile path found in any command line has an
# owner even at a moment when that browser holds no file under it. BROWSER_ARGS_OK is
# tracked apart from the contents for the reason LSOF_OK is: a failed read must keep every
# profile, never read as "no browser is running".
BROWSER_ARGS_OK=0
BROWSER_ARGS=''
if [ "$CACHE_ONLY" -eq 0 ] && BROWSER_ARGS=$(ps -A -ww -o args= 2>/dev/null) && [ -n "$BROWSER_ARGS" ]; then
  BROWSER_ARGS_OK=1
fi

# BROWSER_NAMED is every profile name a command line mentions, one per line, taken in ONE
# pass. It looks for the path's own tail, rod/user-data/<name>, rather than a whole path: the
# name is 64 random bits, so the tail identifies the profile under any spelling of the temp
# dir (symlinked, relative, or with a doubled slash), and matching less of the path can only
# keep more. One pass, because a backlog of thousands of profiles would otherwise scan the
# whole process table once per profile. A pass that fails is an unreadable table.
BROWSER_NAMED=''
if [ "$BROWSER_ARGS_OK" -eq 1 ]; then
  if ! BROWSER_NAMED=$(printf '%s\n' "$BROWSER_ARGS" | awk '
    {
      s = $0
      while ((i = index(s, "rod/user-data/")) > 0) {
        s = substr(s, i + 14)
        n = substr(s, 1, 16)
        if (length(n) == 16 && n !~ /[^0-9a-f]/) print n
      }
    }'); then
    BROWSER_ARGS_OK=0
    BROWSER_NAMED=''
  fi
fi

# browser_profile_named reports whether a running process names `tree` on its command
# line. Every unknown answers yes, so the profile is kept.
browser_profile_named() {
  [ "$BROWSER_ARGS_OK" -eq 1 ] || return 0
  case "
${BROWSER_NAMED}
" in
    *"
${1##*/}
"*) return 0 ;;
  esac
  return 1
}

BROWSER_PROFILE_ROOT="${GO_TMP_ROOT}/rod/user-data"
if [ "$CACHE_ONLY" -eq 0 ] && [ -d "$BROWSER_PROFILE_ROOT" ]; then
  [ "$BROWSER_ARGS_OK" -eq 1 ] ||
    log 'WARNING: ps produced no command lines — every browser test profile will be KEPT'
  browser_seen=0
  browser_deferred=0
  if ! browser_profiles=$(find "$BROWSER_PROFILE_ROOT" -mindepth 1 -maxdepth 1 -type d \
    ! -name "*[!${SAFE_NAME_CHARS}]*" -mmin "+$((BROWSER_PROFILE_MIN_AGE_HOURS * 60))" 2>/dev/null); then
    unknown=$((unknown + 1))
    log "UNKNOWN (scan failed) $BROWSER_PROFILE_ROOT: browser test profiles not examined"
    browser_profiles=''
  fi
  while IFS= read -r tree; do
    [ -n "$tree" ] || continue
    # `find -name` cannot say "exactly sixteen hex digits", so the shape is checked here.
    name=${tree##*/}
    case "$name" in
      *[!0-9a-f]*) continue ;;
    esac
    [ "${#name}" -eq 16 ] || continue
    # A newline in a name would split it into two lines, and a second line of sixteen hex digits
    # passes the shape check while naming a directory in the working directory (monorepo#4287).
    [ "$tree" = "${BROWSER_PROFILE_ROOT%/}/${name}" ] || continue
    if browser_profile_named "$tree"; then
      kept=$((kept + 1))
      log "KEEP  (browser running) $tree"
      continue
    fi
    # Each profile past this point costs a size read and, in apply, its own open-file probe,
    # so a large backlog is drained over several runs. What is left is counted, never dropped
    # silently. A profile kept above is not charged to the limit: it costs nothing, and
    # charging it would let long-lived browsers starve the backlog behind them.
    if [ "$browser_seen" -ge "$BROWSER_PROFILE_MAX" ]; then
      browser_deferred=$((browser_deferred + 1))
      continue
    fi
    browser_seen=$((browser_seen + 1))
    sweep_candidate "$tree" host
  done <<EOF
$browser_profiles
EOF
  if [ "$browser_deferred" -gt 0 ]; then
    log "DEFERRED ${browser_deferred} more browser test profile(s) under ${BROWSER_PROFILE_ROOT} to a later run (limit ${BROWSER_PROFILE_MAX} per run)"
  fi
fi

# ---------------------------------------------------------------------------
# 5. The local container runtime's image store, trimmed only when it exceeds its own budget.
#
# The lanes pull and build images with the `container` CLI for throwaway clusters and image
# checks, and nothing removed any of them. On 2026-10-05 the store held 65 GB, 57 GB of it
# images no container used, while the disk preflight read LOW and this sweep reclaimed 160 MB
# (monorepo#3848). Each unpacked platform variant costs about 2 GB whatever the image's real
# size, so the store grows far faster than the pulls suggest.
# ---------------------------------------------------------------------------

CONTAINER_BUDGET_GB=$(uint_setting BUILD_CACHE_RECLAIM_CONTAINER_BUDGET_GB \
  "${BUILD_CACHE_RECLAIM_CONTAINER_BUDGET_GB:-10}") || exit 2
# Hours since an image was UNPACKED, which is the only local timestamp the store keeps: the
# image's own creation date says when it was built upstream, not when a lane fetched it. An
# image a lane uses every hour is therefore removed too once it is this old, and pulled again
# on its next use. That is the cost of a cache, and it is paid only while over budget.
CONTAINER_IMAGE_MIN_AGE_HOURS=$(uint_setting BUILD_CACHE_RECLAIM_CONTAINER_IMAGE_MIN_AGE_HOURS \
  "${BUILD_CACHE_RECLAIM_CONTAINER_IMAGE_MIN_AGE_HOURS:-24}") || exit 2
CONTAINER_LONG_RUN_HOURS=$(uint_setting BUILD_CACHE_RECLAIM_CONTAINER_LONG_RUN_HOURS \
  "${BUILD_CACHE_RECLAIM_CONTAINER_LONG_RUN_HOURS:-24}") || exit 2
CONTAINER_CLI=${BUILD_CACHE_RECLAIM_CONTAINER_CLI:-container}
CONTAINER_STORE=${BUILD_CACHE_RECLAIM_CONTAINER_STORE:-${HOME:-}/Library/Application Support/com.apple.container}

# container_unknown records a read of the store that could not be made. The store may hold
# tens of gigabytes this sweep then never examined, so the summary is partial, never clean.
container_unknown() {
  unknown=$((unknown + 1))
  log "UNKNOWN: CONTAINER_IMAGES $*"
}

# container_cli runs the runtime with no stdin. Most calls sit inside a loop that reads its
# rows from stdin, and a CLI that prompted would swallow the rest of them.
container_cli() {
  "$CONTAINER_CLI" "$@" </dev/null 2>/dev/null
}

# container_image_usage prints "<size-bytes> <unused-bytes>" for the image store.
container_image_usage() {
  local json
  json=$(container_cli system df --format json) || return 1
  jq -er '
    [.images.sizeInBytes, .images.reclaimable] as $v
    | if ($v | all(type == "number" and . >= 0 and . == floor)) then "\($v[0]) \($v[1])"
      else error("image usage is not two whole numbers") end' <<<"$json" 2>/dev/null
}

# container_list prints every container, running or stopped, as JSON -- but only when each
# one names the image it was created from in the shape this sweep compares against. A
# container that does not is not "created from nothing": its image is unknown, and a list
# holding one cannot show any image to be unused.
container_list() {
  local json
  json=$(container_cli list --all --format json) || return 1
  jq -e '
    type == "array" and all(.[];
      (.configuration.image.reference | type == "string" and length > 0)
      and (.configuration.image.descriptor.digest | type == "string" and startswith("sha256:")))' \
    >/dev/null 2>&1 <<<"$json" || return 1
  printf '%s' "$json"
}

# container_image_in_use reports whether any container, running or stopped, was created from
# the image: 0 in use, 1 not in use, 2 could not tell. A stopped container still needs its
# image to start again, so it counts. A container matches by the image's name, by its digest,
# or by the digest of any of its variants. The list is read fresh on every call, immediately
# before the image it guards is removed.
container_image_in_use() {
  local name=$1 digest=$2 variants=$3 json
  case "$digest" in
    sha256:?*) ;;
    *) return 2 ;;
  esac
  json=$(container_list) || return 2
  jq -e --arg name "$name" --arg digest "$digest" --arg variants "$variants" '
    ($variants | split(",") | map("sha256:" + .)) as $v
    | any(.[]; .configuration.image as $i
        | ($i.reference == $name) or ($i.descriptor.digest == $digest)
          or ($v | index($i.descriptor.digest) != null))' >/dev/null 2>&1 <<<"$json"
  case $? in
    0) return 0 ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

# container_image_old reports the age of an image's unpacked variants: 0 every one is older
# than the threshold, 1 one is younger, 2 none is unpacked on disk, 3 could not tell. A
# variant list that is not plain digests cannot be trusted as a path, and is refused whole
# before it is split, so nothing in it can expand as a pattern.
container_image_old() {
  local variants=$1 hex dir found=0 old
  case "$variants" in
    '' | *[!0-9a-f,]*) return 3 ;;
  esac
  local IFS=,
  for hex in $variants; do
    [ "${#hex}" -eq 64 ] || return 3
    dir="${CONTAINER_STORE}/snapshots/${hex}"
    [ -d "$dir" ] || continue
    found=1
    old=$(find "$dir" -maxdepth 0 -mmin "+$((CONTAINER_IMAGE_MIN_AGE_HOURS * 60))" 2>/dev/null) ||
      return 3
    [ -n "$old" ] || return 1
  done
  [ "$found" -eq 1 ] || return 2
  return 0
}

# container_image_estimate sets CONTAINER_ESTIMATE_MB to the on-disk size of an image's
# unpacked variants that no earlier call counted. Two references to one image share its
# variants, so each is counted once across the sweep. It sets a variable instead of printing,
# because the running list of counted variants would not survive a command substitution.
# It is only called with a variant list container_image_old accepted.
CONTAINER_COUNTED=,
CONTAINER_ESTIMATE_MB=0
container_image_estimate() {
  local variants=$1 hex dir part
  local IFS=,
  CONTAINER_ESTIMATE_MB=0
  for hex in $variants; do
    case "$CONTAINER_COUNTED" in
      *",${hex},"*) continue ;;
    esac
    CONTAINER_COUNTED="${CONTAINER_COUNTED}${hex},"
    dir="${CONTAINER_STORE}/snapshots/${hex}"
    [ -d "$dir" ] || continue
    part=$(size_mb "$dir") || continue
    CONTAINER_ESTIMATE_MB=$((CONTAINER_ESTIMATE_MB + part))
  done
}

# report_long_running_containers names containers that have run longer than the threshold.
# It never stops one: a cluster somebody is using must not be ended by a cache sweep, and
# nothing here can tell an abandoned throwaway from a cluster in use. The line exists so the
# lane that started it can decide. A running container whose start time cannot be read is
# named too, because it cannot be shown to be recent.
report_long_running_containers() {
  local json rows rc id started
  if ! json=$(container_list); then
    container_unknown "container list could not be read — long-running containers not reported"
    return 0
  fi
  rows=$(jq -r --argjson hours "$CONTAINER_LONG_RUN_HOURS" '
      .[]
      | select(.status.state == "running")
      | (.status.startedDate
          | if type == "string" then (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null)
            else null end) as $t
      | select($t == null or (now - $t) > ($hours * 3600))
      | [(.configuration.id | tostring), (if $t == null then "unreadable" else .status.startedDate end)]
      | @tsv' <<<"$json" 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    container_unknown "container list could not be interpreted — long-running containers not reported"
    return 0
  fi
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r id started; do
    [ -n "$id" ] || continue
    case "$id" in
      *[!A-Za-z0-9_.-]*) id='<unprintable id>' ;;
    esac
    case "$started" in
      unreadable)
        log "NOTE  container ${id} running, start time unreadable — left running; the lane that started it decides"
        continue
        ;;
      *[!0-9TZ:.+-]*) started='<unprintable time>' ;;
    esac
    log "NOTE  container ${id} running since ${started} (over ${CONTAINER_LONG_RUN_HOURS}h) — left running; the lane that started it decides"
  done <<<"$rows"
}

reclaim_container_images() {
  local label=CONTAINER_IMAGES usage size_b unused_b size_mb_before budget_mb images rows
  local name digest variants est_mb after after_b freed_mb verdict
  local would=0 deleted=0 unclassified=0

  if [ "$CACHE_ONLY" -eq 1 ] || [ "$CONTAINER_CLI" = off ]; then
    log "${label} disabled — nothing to reclaim"
    return 0
  fi
  if ! command -v "$CONTAINER_CLI" >/dev/null 2>&1; then
    log "${label} no container runtime on this host — nothing to do"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1; then
    container_unknown "jq is not available, so the store cannot be read"
    return 0
  fi
  if ! usage=$(container_image_usage); then
    container_unknown "store usage could not be read (is the container runtime running?)"
    return 0
  fi
  size_b=${usage%% *}
  unused_b=${usage##* }
  case "${size_b}${unused_b}" in
    '' | *[!0-9]*)
      container_unknown "store usage is not numeric"
      return 0
      ;;
  esac
  if [ "${#size_b}" -gt 15 ] || [ "${#unused_b}" -gt 15 ]; then
    container_unknown "store usage is implausibly large"
    return 0
  fi
  size_mb_before=$((10#$size_b / 1048576))
  budget_mb=$((CONTAINER_BUDGET_GB * 1024))
  log "${label} = ${size_mb_before} MB, $((10#$unused_b / 1048576)) MB of it used by no container (budget ${budget_mb} MB)"

  report_long_running_containers

  if [ "$size_mb_before" -le "$budget_mb" ]; then
    log "${label} within budget — keeping (a pulled image is worth more than the space)"
    return 0
  fi

  # Without the unpacked variants no image can be aged, and "nothing was old enough" would
  # then be said of a store this sweep could not see into.
  if [ ! -d "${CONTAINER_STORE}/snapshots" ]; then
    container_unknown "the store's unpacked images were not found under ${CONTAINER_STORE} — nothing removed"
    return 0
  fi

  if ! images=$(container_cli image list --format json) ||
    ! rows=$(jq -er '
      if type != "array" then error("image list is not an array") else .[] end
      | [(.configuration.name // "-" | tostring | if . == "" then "-" else . end),
         (.configuration.descriptor.digest // "-" | tostring | if . == "" then "-" else . end),
         ([.variants[]?.digest | tostring | ltrimstr("sha256:")] | join(",") | if . == "" then "-" else . end)]
      | @tsv' <<<"$images" 2>/dev/null); then
    # An empty list is not a clean answer here: the store has just measured over budget, so
    # the two reads disagree and neither can be trusted.
    container_unknown "image list could not be read, or lists nothing in a store of ${size_mb_before} MB — nothing removed"
    return 0
  fi

  while IFS=$'\t' read -r name digest variants; do
    [ -n "$name" ] || continue
    # The name becomes an argument to the runtime, so it must be a plain image reference.
    case "$name" in
      - | -* | *[!A-Za-z0-9_./:@-]*)
        kept=$((kept + 1))
        unclassified=$((unclassified + 1))
        log "KEEP  (unreadable name) container image"
        continue
        ;;
    esac
    container_image_old "$variants"
    case $? in
      0) ;;
      1)
        kept=$((kept + 1))
        log "KEEP  (unpacked within ${CONTAINER_IMAGE_MIN_AGE_HOURS}h) container image ${name}"
        continue
        ;;
      2)
        kept=$((kept + 1))
        log "KEEP  (not unpacked)  container image ${name}"
        continue
        ;;
      *)
        kept=$((kept + 1))
        unclassified=$((unclassified + 1))
        log "KEEP  (age unknown)   container image ${name}"
        continue
        ;;
    esac
    container_image_in_use "$name" "$digest" "$variants"
    verdict=$?
    if [ "$verdict" -eq 0 ]; then
      kept=$((kept + 1))
      log "KEEP  (in use)        container image ${name}"
      continue
    elif [ "$verdict" -ne 1 ]; then
      kept=$((kept + 1))
      unclassified=$((unclassified + 1))
      log "KEEP  (use unknown)   container image ${name}"
      continue
    fi

    if [ "$MODE" != apply ]; then
      container_image_estimate "$variants"
      est_mb=$CONTAINER_ESTIMATE_MB
      removed=$((removed + 1))
      would=$((would + 1))
      reclaimed_mb=$((reclaimed_mb + est_mb))
      log "WOULD REMOVE  ~${est_mb} MB  container image ${name}"
      continue
    fi

    if container_cli image delete "$name" >/dev/null; then
      removed=$((removed + 1))
      deleted=$((deleted + 1))
      log "REMOVE  container image ${name}"
    else
      kept=$((kept + 1))
      log "KEEP  (delete refused) container image ${name}"
      unclassified=$((unclassified + 1))
    fi
  done <<<"$rows"

  # One UNKNOWN for the sweep, however many images it covers: each is already named above.
  if [ "$unclassified" -gt 0 ]; then
    container_unknown "${unclassified} image(s) could not be classified or removed and were kept"
  fi

  if [ "$MODE" != apply ]; then
    log "${label} would remove ${would} image reference(s) (over budget)"
    return 0
  fi
  [ "$deleted" -gt 0 ] || {
    log "${label} over budget, but no image was removed"
    return 0
  }
  # Judge the result by what the store reports afterwards, not by the delete calls: two
  # references can share one image, and only the last removal frees its space.
  if after=$(container_image_usage); then
    after_b=${after%% *}
    case "$after_b" in
      '' | *[!0-9]*) after_b='' ;;
    esac
  else
    after_b=''
  fi
  if [ -z "$after_b" ] || [ "${#after_b}" -gt 15 ]; then
    container_unknown "removed ${deleted} image reference(s), but the store could not be measured afterwards"
    return 0
  fi
  freed_mb=$((size_mb_before - 10#$after_b / 1048576))
  [ "$freed_mb" -ge 0 ] || freed_mb=0
  reclaimed_mb=$((reclaimed_mb + freed_mb))
  log "${label} removed ${deleted} image reference(s), reclaimed ~${freed_mb} MB"
}

reclaim_container_images

# ---------------------------------------------------------------------------
# 5b. Codex's saved transcripts past the agreed retention (monorepo#4136), and
# 5c. the Codex app's task worktrees past theirs (monorepo#4329), and
# 5d. the Codex automations' evidence folders past theirs (monorepo#5189).
#
# The maintainer chose, on 2026-10-15, to let this helper apply a retention to Codex's
# transcripts, which held ~26 GB with none, and on 2026-10-19 shortened it to 7 days and
# extended it to the Codex app's task worktrees (~21 GB, 706 folders, none ever removed).
# codex-transcript-retention.sh and codex-worktree-retention.sh own the rules (open, in-use,
# uncommitted, unpushed and open-pull-request work kept; both refuse below 7 days); this step
# only runs each in the same mode and carries an UNKNOWN from it into this sweep's exit.
# BUILD_CACHE_RECLAIM_CODEX_TRANSCRIPTS=off and BUILD_CACHE_RECLAIM_CODEX_WORKTREES_RETENTION=off
# On 2026-11-25 the maintainer chose to delete a Codex run's evidence folder after 14 days when no
# open issue or pull request links to it (~56 GB, none ever removed); codex-evidence-retention.sh
# owns that rule and refuses below 14 days. BUILD_CACHE_RECLAIM_CODEX_EVIDENCE_RETENTION=off skips
# it and ..._EVIDENCE_DAYS sets its age.
# skip them; ..._TRANSCRIPT_DAYS and ..._WORKTREE_DAYS set the ages.
# ---------------------------------------------------------------------------
# run_codex_retention <label> <switch> <helper name> <days> <removed-key> <no-op line>
run_codex_retention() {
  local label=$1 switch=$2 name=$3 days=$4 key=$5 noop=$6 helper rc line counts
  if [ "$CACHE_ONLY" -eq 1 ] || [ "$switch" = off ]; then
    log "${label}: skipped (disabled)"
    return 0
  fi
  helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/${name}.sh"
  if [ ! -f "$helper" ]; then
    log "UNKNOWN: ${label}: ${helper} is missing"
    unknown=$((unknown + 1))
    return 0
  fi
  # Hand over the lsof this sweep already resolved, unless the caller named one.
  line=$(CODEX_TRANSCRIPT_RETENTION_LSOF="${CODEX_TRANSCRIPT_RETENTION_LSOF:-${LSOF_BIN:-}}" \
    CODEX_WORKTREE_RETENTION_LSOF="${CODEX_WORKTREE_RETENTION_LSOF:-${LSOF_BIN:-}}" \
    CODEX_EVIDENCE_RETENTION_LSOF="${CODEX_EVIDENCE_RETENTION_LSOF:-${LSOF_BIN:-}}" \
    bash "$helper" "$MODE" "$days" 2>&1)
  rc=$?
  printf '%s\n' "$line" | sed "s/^${name}: /build-cache-reclaim: ${label}: /"
  if [ "$rc" -ne 0 ]; then
    unknown=$((unknown + 1))
  fi
  # Carry the helper's counts into this sweep's summary, which would otherwise report nothing
  # reclaimed after this step deleted gigabytes. Its summary is printed even on an UNKNOWN,
  # so removals made before one are still counted. Exactly one complete summary is required;
  # the only run that prints none is the helper's explicit nothing-to-do no-op.
  if counts=$(printf '%s\n' "$line" | awk -v p="^${name}: summary:" -v k="^${key}=[0-9]+\$" '$0 ~ p {
      c++; n = ""; m = ""
      for (i = 1; i <= NF; i++) {
        if ($i ~ k) { split($i, a, "="); n = a[2] }
        if ($i ~ /^reclaim(ed)?=~[0-9]+$/) { split($i, a, "~"); m = a[2] }
      }
    }
    END { if (c == 1 && n != "" && m != "") print n, m }') && [ -n "$counts" ]; then
    removed=$((removed + ${counts% *}))
    reclaimed_mb=$((reclaimed_mb + ${counts#* }))
  elif [ "$rc" -eq 0 ] && grep -q "^${name}: ${noop}" <<<"$line"; then
    :
  elif [ "$rc" -eq 0 ]; then # a failed helper is already counted above
    log "UNKNOWN: ${label}: the helper gave no single complete summary"
    unknown=$((unknown + 1))
  fi
}

run_codex_retention 'codex transcripts' "${BUILD_CACHE_RECLAIM_CODEX_TRANSCRIPTS:-on}" \
  codex-transcript-retention "${BUILD_CACHE_RECLAIM_CODEX_TRANSCRIPT_DAYS:-7}" 'removed?' \
  'no Codex home at '
run_codex_retention 'codex worktrees' "${BUILD_CACHE_RECLAIM_CODEX_WORKTREES_RETENTION:-on}" \
  codex-worktree-retention "${BUILD_CACHE_RECLAIM_CODEX_WORKTREE_DAYS:-7}" 'removed?' \
  'no Codex worktrees at '
run_codex_retention 'codex evidence' "${BUILD_CACHE_RECLAIM_CODEX_EVIDENCE_RETENTION:-on}" \
  codex-evidence-retention "${BUILD_CACHE_RECLAIM_CODEX_EVIDENCE_DAYS:-14}" 'removed?' \
  'no Codex automations at '

# Report in the mode's own vocabulary. The counters are shared between the two modes, so
# a dry-run summary phrased as apply ("reaped=N, reclaimed=~N MB") states that trees were
# deleted when none were -- and dry-run is the mode the scheduled sibling runs, so that is
# the line an operator actually reads. In a script whose value rests on being trustworthy
# about deletion, that is a reporting defect rather than a cosmetic one.
if [ "$MODE" = apply ]; then
  log "summary: reaped=${removed} kept=${kept} reclaimed=~${reclaimed_mb} MB"
else
  log "summary: would reap=${removed} kept=${kept} would reclaim=~${reclaimed_mb} MB (dry-run: nothing deleted)"
fi
# Measure the volume the reclaimed space lives on, which `/` is not on macOS: there `/` is
# the sealed, read-only system volume, and the caches and temp dirs live on the data volume
# that holds $HOME. APFS volumes share their container's free space, so the free figure
# happened to agree (both read 74Gi on 2026-09-29) while the fullness did not (15% vs 83%),
# and on a host with a separate /home even the free figure differs. -P stops GNU df from
# wrapping a long device name onto a second line, where NR==2 would read the wrong row.
if command -v df >/dev/null 2>&1; then
  log "free now: $(df -P -h "${HOME:-/}" 2>/dev/null | awk 'NR==2{print $4 " (" $5 " used)"}')"
fi

# ---------------------------------------------------------------------------
# 6. What the sweep actually freed, and where the space is when that was not enough
#    (monorepo#3883).
#
# The "reclaimed" figure above adds up folder sizes, and a folder's size is not what removing
# it frees: files shared between copies are counted in full each time (a 39 GB folder of
# browser copies freed almost nothing on 2026-10-06). The volume's own free-space reading,
# taken before and after, is the figure to act on. Other processes write to the volume while
# the sweep runs, so it is a measurement of the volume, not an attribution to this sweep.
# ---------------------------------------------------------------------------
FREE_KB_AFTER=$(free_kb) || FREE_KB_AFTER=''
if [ -n "$FREE_KB_BEFORE" ] && [ -n "$FREE_KB_AFTER" ]; then
  free_change_kb=$((FREE_KB_AFTER - FREE_KB_BEFORE))
  log "free space measured: before=$((FREE_KB_BEFORE / 1024)) MB after=$((FREE_KB_AFTER / 1024)) MB change=$((free_change_kb / 1024)) MB"
else
  log 'free space measured: UNKNOWN — the volume could not be read before and after the sweep'
fi

# report_consumers names the largest entries directly under each root it can measure.
#
# One `du` pass per root, each under its own deadline: macOS has no `timeout`, and a temp dir
# holding tens of GB can take minutes to walk, which a pre-flight step cannot spend. A pass
# that runs out of time is reported as such. `du` prints an entry only once its whole subtree
# is walked, and buffers what it prints, so a stopped pass lists some of the entries that
# finished and never the one still being walked -- which is likely the largest. The report
# says so instead of presenting a short list as the answer. Nothing here removes anything,
# and nothing here is a sweep, so an unmeasured root is said plainly and does not change the
# exit status.
report_consumers() {
  local root canon outfile pid ticks limit state rows seen=''
  local -a root_list
  # Split once, into an array: an unquoted expansion would also glob the directory names.
  IFS=: read -r -a root_list <<<"$1"
  # An empty list is an unbound array to bash 3.2 under `set -u`, and would abort the report.
  [ "${#root_list[@]}" -gt 0 ] || return 0
  for root in "${root_list[@]}"; do
    [ -n "$root" ] || continue
    canon=$(cd -- "$root" 2>/dev/null && pwd -P) || {
      log "CONSUMERS not measured: $root (not a readable directory)"
      continue
    }
    # Two spellings of one directory would list its entries twice.
    case ":${seen}:" in
      *":${canon}:"*) continue ;;
    esac
    seen="${seen}:${canon}"
    outfile=$(mktemp 2>/dev/null) || {
      log "CONSUMERS not measured: $canon (no temp file)"
      continue
    }
    du -x -k -d 1 "$canon" > "$outfile" 2>/dev/null &
    pid=$!
    ticks=0
    limit=$((CONSUMER_SCAN_SECONDS * 5))
    while kill -0 "$pid" 2>/dev/null && [ "$ticks" -lt "$limit" ]; do
      sleep 0.2
      ticks=$((ticks + 1))
    done
    state=complete
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null
      state="partial: stopped after ${CONSUMER_SCAN_SECONDS}s, so the largest entry may be missing"
    fi
    wait "$pid" 2>/dev/null
    # A stopped pass can end mid-row. A last row with no newline is a cut-off path, and a
    # cut-off path names a directory that does not exist, so it is dropped.
    if [ -n "$(tail -c 1 "$outfile" 2>/dev/null)" ]; then
      sed '$d' "$outfile" > "${outfile}.whole" 2>/dev/null && cat -- "${outfile}.whole" > "$outfile"
      rm -f -- "${outfile}.whole"
    fi
    # The root's own total is the last row of a finished pass; only its entries are ranked.
    rows=$(ROOT="$canon" awk -F '\t' '$1 ~ /^[0-9]+$/ && $2 != ENVIRON["ROOT"] { printf "%d\t%s\n", $1 / 1024, $2 }' \
      "$outfile" | sort -rn | awk -F '\t' 'NR <= 5 && $1 > 0')
    rm -f -- "$outfile"
    if [ -z "$rows" ]; then
      log "CONSUMERS not measured: $canon (${state}, no entry sized)"
      continue
    fi
    log "CONSUMERS under $canon (${state}):"
    printf '%s\n' "$rows" | while IFS=$'\t' read -r mb path; do
      log "CONSUMER  ${mb} MB  ${path}"
    done
  done
}

# consumer_roots prints the default roots: the two temp dirs this script sweeps and the
# per-user cache dir, which between them held the space on every disk-full day so far.
consumer_roots() {
  local cache
  cache=$(go_default_cache_dir)
  printf '%s:%s:%s' "$GO_TMP_ROOT" "$TMPDIR_ROOT" "${cache%/go-build}"
}

if [ -n "$FREE_KB_AFTER" ] && [ "$FREE_KB_AFTER" -lt $((LOW_FREE_GB * 1048576)) ]; then
  log "STILL LOW: $((FREE_KB_AFTER / 1048576)) GB free, below ${LOW_FREE_GB} GB, after this sweep"
  CONSUMER_ROOTS=${BUILD_CACHE_RECLAIM_CONSUMER_ROOTS:-$(consumer_roots)}
  if [ "$CONSUMER_ROOTS" = off ]; then
    log 'CONSUMERS not measured: disabled'
  else
    report_consumers "$CONSUMER_ROOTS"
    log 'CONSUMERS note: a size counts files shared with other copies in full, so removing an entry can free far less than its size — check free space before and after.'
  fi
fi
if [ "$unknown" -gt 0 ]; then
  log "UNKNOWN: ${unknown} scan(s) could not be read; the summary above is partial"
  exit 2
fi
exit 0
