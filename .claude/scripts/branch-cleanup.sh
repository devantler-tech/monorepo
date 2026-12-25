#!/usr/bin/env bash
# Native Claude-host adapter: delete spent claude/* branches locally and on the remote.
#
# Usage: branch-cleanup.sh <repo_path> <slug> <manifest> [apply|dry-run] [namespace]
#   apply   (default) — record each deletion to the manifest, then delete
#   dry-run — report what would be deleted; write NOTHING to the manifest
#   Any other MODE value exits non-zero (typos must not silently mean "don't delete"
#   and must not pollute the restore ledger — monorepo#2252 / #2255).
#   namespace = claude (default and only supported value)
#     claude — local + remote sweep of claude/* (this host's native lane)
#   Omitting namespace selects claude; an explicit empty or other value is refused.
#   codex is intentionally unsupported — the Codex sibling owns its own local lane.
#
# SAFETY CONTRACT (fail-closed — every ambiguity resolves to KEEP, every
# infrastructure failure ABORTS the phase that depends on it):
#   KEEP  - any branch that is the head of an OPEN PR       (deleting it would CLOSE the PR)
#   KEEP  - any branch checked out by a worktree            (git refuses anyway; we skip explicitly)
#   KEEP  - the default branch
#   KEEP  - anything outside claude/* (a namespace argument does not grant authority
#           to delete another runtime's branches)
#   KEEP  - a `claude/<word>-<word>-<6hex>` branch that CARRIES WORK (HANDS-OFF: the shape is
#           the maintainer's interactive sessions AND this routine's own, so it is kept unless
#           its tip is an ancestor of the published default branch, i.e. it holds no work at
#           all and `git branch <name> <sha>` recreates it exactly). LOCAL only.
#   LOCAL - delete when not in KEEP (squash-merge means `-d` can't see merges, so `-D` + manifest).
#           Local deletion is restricted to this adapter's native claude/* namespace.
#   REMOTE- delete ONLY with positive evidence: an associated MERGED/CLOSED PR whose recorded head
#           SHA equals the branch's CURRENT SHA (same incarnation — a re-pushed branch invalidates
#           old PR evidence). Commit age is NOT evidence (commit time != push time), so no-PR
#           branches are REPORTED as candidates, never deleted.
#   CAS   - every remote delete uses --force-with-lease pinned to the evidence SHA, so a branch a
#           concurrent session moves between evidence-gathering and deletion is rejected, and the
#           open-PR keep-set is re-fetched immediately before the delete loop.
#   LOCK  - the whole apply pass holds the shared branch-operation lock
#           (`.claude/scripts/branch-op-lock.sh`, monorepo#2209) so a concurrent
#           harness `worktree-add` / `worktree-remove` cannot overlap local
#           deletion. Dry-run (`MODE!=apply`) skips the lock — it deletes nothing.
#
# In apply mode every deletion is recorded (branch -> sha) to the manifest BEFORE the delete, and
# the write is verified — no restore record, no deletion. dry-run never touches the manifest.
#
# OUTPUT (stdout, two lines)
#   1. the counts: deletions, keeps, rejected remote deletes and `cand` (kept for want of evidence,
#      local and remote together).
#   2. what the keeps mean (monorepo#3293):
#        CONVERGED  every kept branch is in use: an open PR head, a worktree checkout or the
#                   default branch. Nothing is waiting on this sweep.
#        RETAINED n n branches are not in use, yet no rule permits deleting them, by reason:
#                   a session-shaped branch (local: only one that carries work), a local branch
#                   with commits on no remote and no matching PR, a remote branch that never had
#                   a PR, one that moved since its PR, one a check could not verify (an unreadable
#                   ref, a failed worktree or open-PR query), or one whose delete was rejected.
#                   A local branch that was unreadable or whose delete was rejected counts here
#                   although line 1 never counted it as a keep. These
#                   are kept ON PURPOSE and are never deleted here; the line exists so a count
#                   that only grows is visible instead of reading as "nothing to do".
#      The exit status is unchanged by either verdict.
set -uo pipefail

REPO_PATH="$1"
SLUG="$2"
MANIFEST="$3"
MODE="${4-apply}"
NAMESPACE="${5-claude}"
errors=0

case "$MODE" in
apply | dry-run) ;;
*)
  echo "$SLUG: ABORT — MODE must be 'apply' or 'dry-run' (got '$MODE')" >&2
  exit 1
  ;;
esac

case "$NAMESPACE" in
claude) ;;
codex)
  echo "$SLUG: ABORT — namespace 'codex' is owned by the Codex sibling; refusing to sweep it" >&2
  exit 2
  ;;
*)
  echo "$SLUG: ABORT — unsupported namespace '$NAMESPACE' (this native adapter supports only claude)" >&2
  exit 2
  ;;
esac

PREFIX="claude"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=branch-op-lock.sh
source "$SCRIPT_DIR/branch-op-lock.sh"

cd "$REPO_PATH" || exit 1
# Resolve to an absolute path so lock release still works if a later step cds.
REPO_PATH=$(pwd)
LOCK_HELD=0
LOCK_RELEASE_FAILED=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT handlers below.
release_branch_op_lock() {
  if [ "$LOCK_HELD" = 1 ]; then
    if branch_op_lock_release "$REPO_PATH"; then
      LOCK_HELD=0
    else
      # A failed release leaves the lock directory in place, so every later branch or worktree
      # operation blocks on it until the TTL expires. Clearing LOCK_HELD here would record a
      # release that did not happen, and discarding the status let the sweep report success over a
      # leaked lock — the one outcome nobody goes looking for.
      LOCK_RELEASE_FAILED=1
      echo "$SLUG: WARN — branch-op lock release FAILED; lock left in place under '$REPO_PATH'" >&2
    fi
  fi
}

# Runs last in every EXIT path. Only ever UPGRADES a clean exit to a failure: an abort code from
# one of the explicit `exit 1` guards above carries a more specific reason and must survive.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT handlers below.
exit_with_lock_status() {
  if [ "$1" -eq 0 ] && [ "$LOCK_RELEASE_FAILED" = 1 ]; then exit 3; fi
  exit "$1"
}

# The two EXIT handlers are functions rather than inline trap bodies so `$?` is captured as the
# handler's FIRST action — the script's real exit status, before any cleanup command overwrites it.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit_pre_tmpfiles() {
  local rc=$?
  release_branch_op_lock
  return_to_default
  exit_with_lock_status "$rc"
}
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local rc=$?
  rm -f "$keep" "$prs" "$keep2"
  release_branch_op_lock
  return_to_default
  exit_with_lock_status "$rc"
}

# --- <repo_path> and <slug> must describe the SAME repository -------------
# The tree that gets deleted from comes from <repo_path>; the keep-set that
# decides what survives is fetched for devantler-tech/<slug>. When they
# disagree, branches are deleted from repository A against repository B's
# open-PR evidence — the safety contract's central promise evaluated against
# the wrong repository. Both checks run BEFORE the checkout is moved and before
# anything is fetched, so a mismatch costs nothing.

# (a) The path must be that repository's own root. An UNINITIALISED SUBMODULE
#     directory is empty, so `cd` succeeds and git resolves UPWARD to the
#     parent — silently, with no error and a zero exit (monorepo#2531).
if ! toplevel=$(git rev-parse --show-toplevel 2>/dev/null) || [ -z "$toplevel" ]; then
  echo "$SLUG: ABORT — '$REPO_PATH' is not inside a git repository" >&2
  exit 2
fi
# Compare by FILESYSTEM IDENTITY, not by string. Two spellings of one directory
# are routine here: git may report an unresolved path where `pwd -P` has followed
# symlinks (macOS /tmp -> /private/tmp), and on a case-insensitive volume (APFS)
# the caller's casing survives in `pwd -P` while git reports its own — so a valid
# sweep reached through a differently-cased path would abort on a string compare.
# `-ef` compares device+inode and is what submodule-init.sh already uses.
here_phys=$(pwd -P)
top_phys=$(cd "$toplevel" 2>/dev/null && pwd -P)
if [ -z "$top_phys" ] || ! [ "$here_phys" -ef "$top_phys" ]; then
  echo "$SLUG: ABORT — '$REPO_PATH' is not the repository root; git resolved upward to a" >&2
  echo "  parent repository, so this sweep would delete from the wrong tree. An" >&2
  echo "  uninitialised submodule is the usual cause — run .claude/scripts/submodule-init.sh" >&2
  exit 2
fi

# (b) Every repository this sweep can reach must be the one the keep-set is
#     fetched for, and when one cannot be tied to the slug a DESTRUCTIVE sweep
#     refuses to run. The URL itself is never echoed — it can carry credentials.
#
# Reduce a remote URL to "owner/repo", or to the empty string when it is not a
# GitHub URL at all.
github_nwo() {
  url_lc=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')

  # The SCHEME decides whether the host means anything. Discarding everything
  # through "://" without checking it accepts `file://github.com/owner/repo`,
  # which git resolves as a LOCAL path (/owner/repo) while this script would go
  # on to fetch its keep-set from GitHub — deleting branches in one repository
  # against another's evidence. Only GitHub-capable network transports qualify;
  # every other scheme is left unverifiable, which apply mode already refuses.
  scan=$url_lc
  case "$scan" in
  *://*)
    case "${scan%%://*}" in
    https | http | ssh | git) scan=${scan#*://} ;;
    *)
      printf '%s' ""
      return
      ;;
    esac
    ;;
  esac

  # Drop any userinfo BEFORE looking for the host. In "scheme://user:token@host/path"
  # the credential itself may contain "github.com", and a search for the first
  # occurrence would latch onto THAT — leaving the token inside the value this
  # script goes on to print in its mismatch message.
  auth=${scan%%/*} # authority: up to the first path slash
  rest=${scan#"$auth"}
  case "$auth" in
  *@*) auth=${auth##*@} ;; # keep only what follows the LAST '@'
  esac
  scan=$auth$rest

  # Match the host at the START of what remains, never as a substring: a
  # "mygithub.com/owner/repo" origin is a different host and must not be read as
  # GitHub's, which a substring test would do.
  nwo=""
  case "$scan" in
  github.com:* | github.com/*)
    nwo=${scan#github.com}
    case "$nwo" in
    :*)
      nwo=${nwo#:}
      # After ':' this is EITHER an explicit port ("443/owner/repo") or the
      # scp-style path ("owner/repo"). Only an all-digit first segment is a
      # port; anything else is the owner and must be kept.
      case "${nwo%%/*}" in
      '' | *[!0-9]*) ;;
      *) nwo=${nwo#*/} ;;
      esac
      ;;
    /*) nwo=${nwo#/} ;;
    esac
    # A query or fragment can carry a CREDENTIAL (".../ksail.git?access_token=…").
    # Left attached it also defeats the .git strip below, so the comparison fails
    # and the mismatch message prints the token. Cut both before anything else.
    nwo=${nwo%%\?*}
    nwo=${nwo%%#*}
    # Trailing slash BEFORE the .git suffix: ".../ksail.git/" must reduce to
    # "devantler-tech/ksail", and stripping ".git" first would leave the slash.
    nwo=${nwo%/}
    nwo=${nwo%.git}
    # A GitHub repository is exactly two path components. Anything else is a
    # URL shape this parser does not understand, and guessing at it is how a
    # stray suffix reaches the log — leave it unverifiable instead.
    case "$nwo" in
    */*/* | */) nwo="" ;;
    */*) ;;
    *) nwo="" ;;
    esac
    ;;
  esac
  printf '%s' "$nwo"
}

slug_lc=$(printf 'devantler-tech/%s' "$SLUG" | tr '[:upper:]' '[:lower:]')

# Check the FETCH url and every PUSH url. The keep-set is fetched from the first,
# but `git push origin --delete` writes to the second, and they diverge whenever
# `remote.origin.pushurl` or a `pushInsteadOf` rewrite is configured — both of
# which `get-url --push --all` resolves. Validating only the fetch url would let
# a sweep delete branches from a repository the keep-set never described.
# With neither configured, git returns the fetch url here, so this degrades to
# the same single check.
check_remote_identity() {
  _kind="$1"
  _url="$2"
  _nwo=$(github_nwo "$_url")
  if [ -n "$_nwo" ]; then
    if [ "$_nwo" != "$slug_lc" ]; then
      # Name the value actually COMPARED ($slug_lc), not just the raw argument.
      # <slug> is a bare repo name and the owner is prepended, so an
      # owner-qualified argument prints an identical-looking pair otherwise:
      #   slug 'devantler-tech/x' ... whose origin is 'devantler-tech/x'
      echo "$SLUG: ABORT — slug '$SLUG' (resolved to '$slug_lc') does not match the checkout" >&2
      echo "  at '$REPO_PATH', whose $_kind is '$_nwo'. The keep-set would be fetched for the" >&2
      echo "  wrong repository. <slug> is a BARE repo name — 'devantler-tech/' is prepended." >&2
      exit 2
    fi
  elif [ "$MODE" = "apply" ] && [ "${BRANCH_CLEANUP_ALLOW_UNVERIFIABLE_ORIGIN:-}" != "1" ]; then
    # Check (a) proved the tree is SOME repository's root, but nothing ties this
    # remote to <slug> while the keep-set is still fetched for
    # devantler-tech/<slug>. A wrong slug here deletes real branches against
    # another repository's open-PR evidence — irreversible for an unpushed local
    # branch, and it CLOSES the PR for a remote one — so the unverifiable case
    # fails CLOSED rather than proceeding on an unchecked assumption.
    # dry-run is exempt: it deletes nothing.
    echo "$SLUG: ABORT — the $_kind of the checkout at '$REPO_PATH' has no GitHub origin," >&2
    echo "  so it cannot be tied to slug '$SLUG' and a destructive sweep would run against" >&2
    echo "  unverified evidence. Point it at devantler-tech/$SLUG, or re-run with 'dry-run'." >&2
    echo "  A hermetic fixture declares itself with BRANCH_CLEANUP_ALLOW_UNVERIFIABLE_ORIGIN=1." >&2
    exit 2
  fi
}

origin_url=$(git remote get-url origin 2>/dev/null) || origin_url=""
check_remote_identity "origin" "$origin_url"

push_urls=$(git remote get-url --push --all origin 2>/dev/null) || push_urls=""
while IFS= read -r _push_url; do
  [ -n "$_push_url" ] || continue
  check_remote_identity "push destination" "$_push_url"
done <<EOF
$push_urls
EOF

# An agent-independent endpoint for the same repository, used only when the
# configured transport cannot read refs (monorepo#3503). On this host the SSH
# agent is routinely empty, so `git fetch origin` fails while HTTPS through
# `gh auth git-credential` succeeds; the sweep then aborted before any keep-set
# logic and the mandated end-of-tick hygiene silently never ran.
#
# It is built from $slug_lc — the value check_remote_identity has ALREADY proven
# equals this checkout's origin — never by re-parsing the URL. That keeps the
# "the keep-set is fetched for the repository we verified" property exact, and it
# cannot carry a credential: there is no userinfo to inherit. Empty when the
# origin is not a verified GitHub remote, so the unverifiable case keeps aborting.
HTTPS_ENDPOINT=""
if [ -n "$(github_nwo "$origin_url")" ]; then
  HTTPS_ENDPOINT="https://github.com/$slug_lc.git"
fi
# Where the delete loop writes. Only ever moved off "origin" once the fallback has
# actually proven readable, so a working configured transport is left untouched.
REMOTE_ENDPOINT="origin"

# The URL git will actually PUSH to for the explicit argument $1, given its fetch
# rewrite $2. Mirrors git: the longest matching url.<base>.pushInsteadOf wins, and
# with none matching the push uses the insteadOf-rewritten fetch URL. There is no
# plumbing command that reports this for a bare URL, so it is resolved here.
fallback_push_url() {
  _pu_url="$1"
  _pu_best=""
  _pu_len=0
  while IFS= read -r -d '' _pu_entry; do
    _pu_key=${_pu_entry%%$'\n'*}
    _pu_prefix=${_pu_entry#*$'\n'}
    _pu_base=${_pu_key#url.}
    _pu_base=${_pu_base%.pushinsteadof}
    case "$_pu_url" in
    "$_pu_prefix"*)
      if [ "${#_pu_prefix}" -gt "$_pu_len" ]; then
        _pu_len=${#_pu_prefix}
        _pu_best="$_pu_base${_pu_url#"$_pu_prefix"}"
      fi
      ;;
    esac
  done < <(git config -z --get-regexp '^url\..*\.pushinsteadof$' 2>/dev/null)
  if [ -n "$_pu_best" ]; then printf '%s' "$_pu_best"; else printf '%s' "$2"; fi
}

# The fallback URL is an explicit argument, so url.*.insteadOf and pushInsteadOf
# rules rewrite it. The keep-set and the deletions must both reach the repository
# the identity check verified, so resolve where each will ACTUALLY go and hold it to
# the same rule as origin: a GitHub destination must be this slug, and one with no
# GitHub identity is accepted only where an unverifiable origin would be (dry-run,
# or a fixture declaring itself). Fails closed and never prints either URL.
fallback_endpoint_verified() {
  _fe_fetch=$(git ls-remote --get-url "$HTTPS_ENDPOINT" 2>/dev/null) || return 1
  [ -n "$_fe_fetch" ] || return 1
  _fe_push=$(fallback_push_url "$HTTPS_ENDPOINT" "$_fe_fetch")
  for _fe_url in "$_fe_fetch" "$_fe_push"; do
    _fe_nwo=$(github_nwo "$_fe_url")
    if [ -n "$_fe_nwo" ]; then
      [ "$_fe_nwo" = "$slug_lc" ] || return 1
    elif [ "$MODE" = "apply" ] && [ "${BRANCH_CLEANUP_ALLOW_UNVERIFIABLE_ORIGIN:-}" != "1" ]; then
      return 1
    fi
  done
}

# DEFAULT reads the LOCAL origin/HEAD (set at clone) and needs no fresh fetch,
# so the checkout-restoration path can be armed BEFORE fetching.
DEFAULT=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
DEFAULT="${DEFAULT:-main}"

# Return the checkout to where it belongs, FIRST (and again on any abort, via
# trap): a repo left on its tick's claude/* branch would otherwise keep that
# branch in the worktree keep-set forever, and an abort must not strand the
# checkout. A DETACHED start is preserved as-is — an initialized submodule sits
# detached at its superproject pin, and checking out the default branch there
# would silently move it off the pin (superproject drift).
START_BRANCH=$(git branch --show-current 2>/dev/null)
# Is the default branch checked out in some worktree? Only ever consulted after a
# return-to-default checkout has already FAILED, and only while this checkout sits
# on some other branch — so a hit is necessarily a DIFFERENT worktree, and no
# fragile path comparison is needed (macOS resolves /var and /tmp through symlinks,
# so comparing worktree paths would be the unreliable half of this test).
#
# monorepo#2489: every run works in a per-run worktree while the primary checkout
# holds the default branch, and git refuses one branch in two worktrees. So the
# return-to-default checkout can NEVER succeed from a session worktree. That is the
# documented steady state — the scheduled worktree sweep reaps the session worktree
# and frees its branch — not a fault, so it must not poison the exit code. A
# checkout that fails for any OTHER reason still must.
#
# Fails closed: a failed enumeration (pipefail is on) returns non-zero, so the
# caller reports the error rather than silently suppressing it.
default_checked_out_somewhere() {
  git worktree list --porcelain 2>/dev/null | awk -v want="refs/heads/$DEFAULT" '
    /^branch / { if (substr($0, 8) == want) found = 1 }
    END { exit found ? 0 : 1 }
  '
}
return_to_default() {
  local cur
  cur=$(git branch --show-current 2>/dev/null)
  if [ -z "$START_BRANCH" ]; then
    sw="detached start (submodule pin) — left as-is"
    return
  fi
  if [ "$cur" != "$DEFAULT" ]; then
    git checkout "$DEFAULT" -q 2>/dev/null
    local now
    now=$(git branch --show-current 2>/dev/null)
    if [ "$now" = "$DEFAULT" ]; then
      sw="-> $DEFAULT"
    elif default_checked_out_somewhere; then
      sw="$DEFAULT held by another worktree — left on '${now:-detached}'"
    else
      sw="FAILED to reach $DEFAULT (on '${now:-detached}')"
      errors=$((errors + 1))
    fi
  else sw="already on $DEFAULT"; fi
}
sw=""
# Arm restoration BEFORE the fetch (superseded by the tmpfile trap below once it
# is installed): an attached claude/* checkout whose fetch then fails must still
# be returned to the default branch, or it stays worktree-protected on the next
# sweep and defeats the end-of-tick return-and-reap guarantee. Always release
# the branch-op lock on the way out when we hold it.
trap on_exit_pre_tmpfiles EXIT
return_to_default

# Stale refs make every later judgement wrong — abort the whole run on fetch
# failure (the EXIT trap above still returns the checkout to the default first).
if ! git fetch origin --prune -q 2>/dev/null; then
  # The configured transport could not read refs. Retry once over the verified
  # HTTPS endpoint before giving up: an explicit refspec is required because a
  # URL argument has no configured fetch refspec, and without it refs/remotes/origin/*
  # is never updated and every later judgement runs on stale refs anyway.
  #
  # Still fails CLOSED — if this read also fails, the abort stands. The URL is
  # never echoed on any path here, matching the rule the identity check follows.
  if [ -n "$HTTPS_ENDPOINT" ] && ! fallback_endpoint_verified; then
    echo "$SLUG: ABORT — git fetch failed, and the HTTPS fallback is redirected by a url.*.insteadOf" >&2
    echo "  or pushInsteadOf rule to a destination not verified as devantler-tech/$SLUG; refusing" >&2
    echo "  to fetch the keep-set or delete branches there." >&2
    exit 1
  fi
  if [ -z "$HTTPS_ENDPOINT" ] ||
    ! git fetch --prune -q "$HTTPS_ENDPOINT" "+refs/heads/*:refs/remotes/origin/*" 2>/dev/null; then
    echo "$SLUG: ABORT — git fetch failed; refusing to act on stale refs" >&2
    exit 1
  fi
  echo "$SLUG: NOTE — origin unreadable over its configured transport; refreshed over HTTPS" >&2
  REMOTE_ENDPOINT="$HTTPS_ENDPOINT"
fi

# Resolve the published default tip ONCE, after the fetch, for `holds_no_work`. A branch
# whose tip is an ancestor of this commit is pure published history and may be reaped
# whatever its name shape.
#
# Report when it cannot be resolved instead of letting the rule lapse in silence. This
# whole defect family — #3114, #3153, #3293, #3388, #3164, #3018, #2774 — shares one shape:
# every member fails SAFELY, and failing safely is exactly why none of them surfaces, since
# a fail-closed skip and a converged sweep print the same thing. A silently disabled reap
# rule would be the next member.
DEFAULT_TIP=$(git rev-parse --verify --quiet "refs/remotes/origin/${DEFAULT}" 2>/dev/null || true)
if [ -z "$DEFAULT_TIP" ]; then
  echo "$SLUG: WARN — cannot resolve refs/remotes/origin/$DEFAULT; the pure-history reap is DISABLED" >&2
  echo "  for this run, so shape-exempt branches are all kept. This is a fail-closed skip, not a" >&2
  echo "  converged sweep — do not read the keep count as 'nothing to reap'." >&2
fi

# Serialise against harness worktree create/remove (monorepo#2209). Dry-run
# skips the lock so a stuck holder cannot block a report-only sweep.
if [ "$MODE" = "apply" ]; then
  if ! branch_op_lock_acquire "$REPO_PATH" >/dev/null; then
    echo "$SLUG: ABORT — branch-operation lock unavailable; refusing local deletion without serialisation" >&2
    exit 1
  fi
  LOCK_HELD=1
fi

# Verified manifest write: no restore record, no deletion.
manifest_write() {
  if ! printf '%s\n' "$1" >>"$MANIFEST" 2>/dev/null; then
    echo "$SLUG: ABORT — manifest write to '$MANIFEST' failed; refusing to delete without a restore record" >&2
    exit 1
  fi
}

# Name a failed gh query's cause class from its stderr, so an abort is diagnosable
# from the message alone (monorepo#2511). A missing repository or bad credentials
# fail identically on every retry; a rate limit or transport failure is worth
# retrying. The class only shapes the message: every caller still aborts.
gh_failure_reason() { # <stderr-file>
  local err
  err=$({ tr '[:upper:]' '[:lower:]' <"$1"; } 2>/dev/null || true)
  # gh repeats the queried repository in its errors. Drop it first, so a slug that
  # happens to contain "timeout" or "not found" cannot pick the class. Prefix and
  # suffix removal with a quoted pattern stays literal, including on bash 3.2.
  while [[ -n "$slug_lc" && "$err" == *"$slug_lc"* ]]; do
    err="${err%%"$slug_lc"*}${err#*"$slug_lc"}"
  done
  case "$err" in
  # Before "not found": bash reports a missing gh as "gh: command not found",
  # which would otherwise read as a missing repository.
  *"command not found"*)
    echo "gh CLI not found on PATH (install gh or fix PATH; a retry will not help)"
    ;;
  *"rate limit"* | *"abuse detection"* | *"http 429"* | *"http 5"[0-9][0-9]* | *"timeout"* | *"timed out"* | *"context deadline exceeded"* | *"error connecting"* | *"connection reset"* | *"connection refused"* | *"dial tcp"* | *"tls handshake"* | *"no such host"* | *"unexpected eof"* | *": eof"*)
    echo "transient API or transport failure (retryable)"
    ;;
  *"could not resolve to a repository"* | *"http 404"* | *"not found"*)
    # GitHub answers the same way for a missing repository and for one these
    # credentials cannot see, so the class names both.
    echo "repository not found or not visible to these credentials (check the slug; a retry will not help)"
    ;;
  *"http 401"* | *"bad credentials"* | *"authentication"* | *"gh auth login"* | *"http 403"* | *"resource not accessible"*)
    echo "authentication failed or access denied (fix credentials; a retry will not help)"
    ;;
  *) echo "unclassified failure (see the gh output below)" ;;
  esac
}

# Abort on a failed gh query, naming what was queried and why it failed.
abort_gh_query() { # <what> <stderr-file> <consequence>
  echo "$SLUG: ABORT — $1 for 'devantler-tech/$SLUG' failed: $(gh_failure_reason "$2"); $3" >&2
  echo "  gh: $(head -n 1 "$2" 2>/dev/null | cut -c1-200)" >&2
  rm -f "$2"
  exit 1
}

# Fetch the open-PR head list; ABORT on failure (an empty keep-set on a failed
# query is the catastrophic fail-open: it would delete every open PR's branch).
fetch_open_heads() {
  local out errf
  errf=$(mktemp)
  if ! out=$(gh pr list --repo "devantler-tech/$SLUG" --state open --limit 300 \
    --json headRefName --jq '.[].headRefName' 2>"$errf"); then
    abort_gh_query "open-PR query" "$errf" "keep-set cannot be trusted"
  fi
  rm -f "$errf"
  printf '%s\n' "$out"
}

# --- KEEP set -------------------------------------------------------------
keep=$(mktemp)
prs=$(mktemp)
keep2=$(mktemp)
trap on_exit EXIT
# Capture the worktree enumeration SEPARATELY and ABORT on failure: the REMOTE
# delete loop trusts this one snapshot for its worktree KEEP rule (the local loop
# re-checks per branch, the remote loop does not), so a silently-empty list here
# could let a checked-out lane branch with merged/closed PR evidence have its
# upstream deleted — violating the documented worktree KEEP guarantee. A failed
# enumeration means the keep-set cannot be trusted.
if ! wt_branches=$(git worktree list --porcelain 2>/dev/null); then
  echo "$SLUG: ABORT — worktree enumeration failed; keep-set cannot be trusted" >&2
  exit 1
fi
{
  fetch_open_heads
  printf '%s\n' "$wt_branches" | awk '/^branch /{sub("refs/heads/","",$2); print $2}'
  printf '%s\n' "$DEFAULT"
} >>"$keep"

# --- PR evidence map for remote decisions ----------------------------------
# newest-first per branch: state + the head SHA the PR evidence belongs to.
# Bounded evidence is FAIL-CLOSED: a merged PR older than the newest 1000
# results yields "no evidence" => KEEP/candidate, never a deletion.
prs_err=$(mktemp)
if ! gh pr list --repo "devantler-tech/$SLUG" --state all --limit 1000 \
  --json headRefName,state,headRefOid,headRepositoryOwner \
  --jq '.[]|select(.headRepositoryOwner.login=="devantler-tech")|"\(.headRefName)\t\(.state)\t\(.headRefOid)"' 2>"$prs_err" >"$prs"; then
  abort_gh_query "PR-state query" "$prs_err" "remote evidence unavailable"
fi
rm -f "$prs_err"

is_kept() { grep -Fxq "$1" "$keep"; }

# HANDS-OFF the maintainer's INTERACTIVE Claude work. The maintainer also drives
# Claude Code interactively; those sessions use the harness's random-slug worktree
# branch `claude/<adjective>-<name>-<6hex>` (e.g. claude/unruffled-kepler-f3e922),
# marked HANDS-OFF in AGENTS.md. This routine's OWN branches are `claude/<area>-<desc>`
# and never carry a trailing 6-hex slug, so skip anything that does — fail-closed (an
# ambiguous match is KEPT, never reaped), so a merged/closed interactive PR's branch is
# never mistaken for one of this routine's spent per-run worktrees.
# This exemption belongs to the native Claude harness used by this adapter.
is_interactive_slug() {
  [ "$NAMESPACE" = "claude" ] || return 1
  # The harness names every per-session worktree branch `claude/<word>-<word>-<6hex>`
  # (the maintainer's interactive sessions AND the scheduled routine's own), so that
  # whole shape stays HANDS-OFF. Match it WHOLE: testing only the trailing segment
  # also swallowed longer routine `<area>-<desc>-<6hex>` names, which could then never
  # be reaped even with a SHA-matched MERGED PR. A routine slug that is itself exactly
  # two words plus a 6-hex suffix stays exempt: it is shape-identical to a harness
  # branch, and erring toward KEEP is the safe direction. Measured on this host 2026-08-25 —
  # 201 of 1066 local claude/* branches over-exempted, 15 with a merged PR at the
  # exact head SHA (monorepo#2708).
  [[ "${1#"$PREFIX"/}" =~ ^[a-z]+-[a-z]+-[0-9a-f]{6}$ ]]
}

# The shape exemption above protects the maintainer's interactive WORK, and a branch whose
# tip is an ancestor of the published default branch carries none: every commit reachable
# from it is already in `origin/$DEFAULT`'s history, so the local ref is a pointer into
# published history and `git branch <name> <sha>` recreates it exactly. Deleting one
# destroys nothing, whoever created it — so the exemption has nothing to protect there.
#
# This is what makes the sweep converge. The premise `is_interactive_slug` was written on
# — that only the maintainer's sessions carry a 6-hex slug — is false in this deployment:
# the harness names EVERY per-session worktree branch `claude/<word>-<word>-<6hex>`,
# scheduled runs included, so each tick mints one more immortal branch. Measured on this
# host 2026-09-22 (monorepo#3114): of 1591 local `claude/*` branches, 1407 were kept by
# the shape exemption alone, and 1404 of those were ancestors of `origin/main` — pure
# history. Only 2 were held by an open PR and 114 by a worktree.
#
# Deliberately STRICTER than "reachable from some remote ref": a pushed interactive branch
# is reachable from its own `origin/claude/*` ref while still carrying real work, and that
# ref can be pruned later. An ancestor of the default branch cannot lose that property.
# Fail-closed in every direction — `--is-ancestor` exits non-zero for "no" AND for any
# error, and an unresolvable default tip disables the rule entirely (reported, below).
holds_no_work() {
  [ -n "$DEFAULT_TIP" ] || return 1
  git merge-base --is-ancestor "$1" "$DEFAULT_TIP" 2>/dev/null
}
pr_evidence() { awk -F'\t' -v b="$1" '$1==b{print $2 "\t" $3; exit}' "$prs"; }

l_del=0
r_del=0
l_keep=0
r_keep=0
candidates=0
r_rej=0
# Why each kept branch was kept (monorepo#3293). `keep` alone cannot tell a branch that is in
# use from one that is spent yet may not be deleted, so a sweep that can never converge printed
# the same `-0` as one with nothing to do. These counters change no decision.
l_inuse=0
l_session=0
l_unpushed=0
l_unver=0
l_rej=0
r_inuse=0
r_session=0
r_nopr=0
r_moved=0
r_unver=0

# --- LOCAL (claude only) --------------------------------------------------
if [ "$NAMESPACE" = "claude" ]; then
  while IFS= read -r b; do
    [ -z "$b" ] && continue
    if is_kept "$b"; then
      l_inuse=$((l_inuse + 1))
      l_keep=$((l_keep + 1))
      continue
    fi
    if is_interactive_slug "$b" && ! holds_no_work "$b"; then
      l_session=$((l_session + 1))
      l_keep=$((l_keep + 1))
      continue
    fi
    sha=$(git rev-parse "$b" 2>/dev/null) || {
      l_unver=$((l_unver + 1))
      continue
    }
    # Never lose unpushed work: delete only when the tip is reachable from SOME
    # remote ref, OR a MERGED/CLOSED PR accounts for this exact sha (a
    # squash-merged branch whose remote ref was already pruned is reachable
    # from nothing, yet its work is safely in the PR record). Otherwise keep as
    # a candidate.
    ev=$(pr_evidence "$b")
    st="${ev%%$'\t'*}"
    ev_sha="${ev#*$'\t'}"
    if [ -z "$(git branch -r --contains "$sha" 2>/dev/null | head -1)" ] &&
      { [ "$st" != "MERGED" ] && [ "$st" != "CLOSED" ] || [ "$ev_sha" != "$sha" ]; }; then
      l_unpushed=$((l_unpushed + 1))
      candidates=$((candidates + 1))
      l_keep=$((l_keep + 1))
      continue
    fi
    if [ "$MODE" = "apply" ]; then
      # Record BEFORE delete (and only in apply): dry-run must leave the
      # restore ledger byte-identical (monorepo#2252 / #2255).
      manifest_write "$(printf '%s\tlocal\t%s\t%s' "$SLUG" "$b" "$sha")"
      # update-ref -d BYPASSES the checked-out-branch refusal `git branch -D`
      # has, so re-check the live worktree list right before deleting — a
      # concurrent session may have checked the branch out since the keep-set
      # snapshot. Capture the enumeration SEPARATELY and fail CLOSED (keep) if it
      # errors: piping the failing command straight into grep would let a
      # transient worktree-metadata read error read as "checked out nowhere",
      # and update-ref would then delete a branch live in another worktree,
      # leaving that worktree on a dangling/unborn HEAD.
      if ! wt_list=$(git worktree list --porcelain 2>/dev/null); then
        echo "$SLUG: keep '$b' — worktree enumeration failed; refusing to delete (fail-closed)" >&2
        l_unver=$((l_unver + 1))
        l_keep=$((l_keep + 1))
        errors=$((errors + 1))
        continue
      fi
      # Feed grep directly instead of through a pipe. This script runs under
      # `pipefail`, and `grep -Fxq` exits at the first match — so with a pipe the
      # still-writing `printf` takes SIGPIPE (141) and pipefail reports THAT as
      # the pipeline status, turning "is checked out" into "is checked out
      # nowhere" and deleting the branch this very check exists to protect.
      # Size-dependent, hence easy to miss: correct up to ~2 worktree entries,
      # wrong from ~5 up. Do NOT "simplify" this back into a pipeline, and do
      # not fix such a case by dropping pipefail (monorepo#2674).
      if grep -Fxq "branch refs/heads/$b" <<<"$wt_list"; then
        echo "$SLUG: keep '$b' — checked out by a worktree since the snapshot" >&2
        l_inuse=$((l_inuse + 1))
        l_keep=$((l_keep + 1))
        continue
      fi
      # CAS delete: update-ref -d with the expected old value refuses if a
      # concurrent session re-pointed the ref after evidence-gathering.
      if git update-ref -d "refs/heads/$b" "$sha" >/dev/null 2>&1; then
        l_del=$((l_del + 1))
      else
        echo "$SLUG: WARN — local delete of '$b' rejected (ref moved) or failed" >&2
        l_rej=$((l_rej + 1))
        errors=$((errors + 1))
      fi
    else l_del=$((l_del + 1)); fi
  done < <(git branch --list "${PREFIX}/*" --format='%(refname:short)')
fi

# --- REMOTE ---------------------------------------------------------------
# Re-fetch the open-PR keep-set IMMEDIATELY before the delete loop: a PR opened
# while we were working must re-protect its branch (ABORTs on query failure).
fetch_open_heads >"$keep2"
re_kept() { grep -Fxq "$1" "$keep2" || grep -Fxq "$1" "$keep"; }

while IFS= read -r rb; do
  b="${rb#origin/}"
  [ -z "$b" ] && continue
  if re_kept "$b"; then
    r_inuse=$((r_inuse + 1))
    r_keep=$((r_keep + 1))
    continue
  fi
  if is_interactive_slug "$b"; then
    r_session=$((r_session + 1))
    r_keep=$((r_keep + 1))
    continue
  fi
  sha=$(git rev-parse "$rb" 2>/dev/null) || {
    r_unver=$((r_unver + 1))
    r_keep=$((r_keep + 1))
    continue
  }
  ev=$(pr_evidence "$b")
  st="${ev%%$'\t'*}"
  ev_sha="${ev#*$'\t'}"
  if [ "$st" != "MERGED" ] && [ "$st" != "CLOSED" ]; then
    # No PR evidence. Commit age is NOT push age — a recent push of old commits
    # would look stale — so no-PR branches are candidates to REPORT, never delete.
    r_nopr=$((r_nopr + 1))
    candidates=$((candidates + 1))
    r_keep=$((r_keep + 1))
    continue
  fi
  if [ "$ev_sha" != "$sha" ]; then
    # The PR evidence belongs to an older incarnation of this branch name; the
    # current ref carries commits no PR accounts for. Keep it.
    r_moved=$((r_moved + 1))
    r_keep=$((r_keep + 1))
    continue
  fi
  if [ "$MODE" = "apply" ]; then
    # Record BEFORE delete (and only in apply): dry-run must leave the
    # restore ledger byte-identical (monorepo#2252 / #2255).
    manifest_write "$(printf '%s\tremote\t%s\t%s\t%s' "$SLUG" "$b" "$sha" "$st")"
    # Final per-branch TOCTOU guard: a PR can open between the loop-level
    # keep-set refresh and this very deletion. Fail closed on query failure.
    # RESIDUAL RISK (accepted, no server-side conditional delete exists): a PR
    # opened in the milliseconds between this query and the push below would
    # be closed by the deletion; the manifest sha makes that restorable
    # (push the sha back, reopen the PR).
    open_now=$(gh pr list --repo "devantler-tech/$SLUG" --state open --head "$b" \
      --json number --jq 'length' 2>/dev/null)
    if [ -z "$open_now" ] || [ "$open_now" != "0" ]; then
      echo "$SLUG: keep '$b' — open-PR recheck non-empty or failed" >&2
      # A non-zero answer is an open PR. An EMPTY one is a failed query: the branch is kept,
      # but nothing showed it is in use, so it must not read as a finished sweep.
      if [ -n "$open_now" ]; then r_inuse=$((r_inuse + 1)); else r_unver=$((r_unver + 1)); fi
      r_keep=$((r_keep + 1))
      continue
    fi
    # CAS delete: rejected if the remote ref moved off the evidence SHA.
    # $REMOTE_ENDPOINT is "origin" unless the fetch had to fall back, in which case
    # pushing to "origin" would fail on the same dead transport. The lease pins an
    # explicit SHA, so it does not depend on remote-tracking refs either way.
    if git push --force-with-lease="refs/heads/$b:$sha" "$REMOTE_ENDPOINT" ":refs/heads/$b" >/dev/null 2>&1; then
      r_del=$((r_del + 1))
    else
      echo "$SLUG: WARN — remote delete of '$b' rejected (ref moved or push failed); kept" >&2
      r_rej=$((r_rej + 1))
      r_keep=$((r_keep + 1))
    fi
  else r_del=$((r_del + 1)); fi
done < <(git branch -r --list "origin/${PREFIX}/*" --format='%(refname:short)')

printf '%-24s ns=%-6s local: -%-4s keep %-3s | remote: -%-3s keep %-3s rej %-2s cand %-3s | %s\n' \
  "$SLUG" "$NAMESPACE" "$l_del" "$l_keep" "$r_del" "$r_keep" "$r_rej" "$candidates" "$sw"

# Say whether the keeps above are a finished sweep or work it is not allowed to finish. A kept
# branch is either IN USE (an open PR head, a worktree checkout, the default branch) or RETAINED:
# spent-looking, but every deletion rule refused it. Only the second kind can accumulate
# forever, and one line of counts hid it for months (monorepo#3293).
retained=$((l_session + l_unpushed + l_unver + l_rej + r_session + r_nopr + r_moved + r_unver + r_rej))
if [ "$retained" -gt 0 ]; then
  printf '%s RETAINED %s: not in use, yet no rule permits deleting them | local: %s session-shaped with work, %s unpushed, %s unverified, %s whose delete was rejected | remote: %s session-shaped, %s without a PR, %s moved since their PR, %s unverified, %s whose delete was rejected | in use: local %s, remote %s\n' \
    "$SLUG" "$retained" "$l_session" "$l_unpushed" "$l_unver" "$l_rej" "$r_session" "$r_nopr" "$r_moved" "$r_unver" "$r_rej" "$l_inuse" "$r_inuse"
else
  printf '%s CONVERGED: every kept branch is in use | local %s, remote %s\n' "$SLUG" "$l_inuse" "$r_inuse"
fi

[ "$errors" -gt 0 ] && exit 3
exit 0
