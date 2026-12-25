#!/usr/bin/env bash
# plugin-definition-refresh.sh — move the runtime's installed plugin ONTO the consumer's pin,
# and refuse to move it anywhere else.
#
# WHY THIS IS GATED RATHER THAN A PAIR OF COMMANDS
#
# `plugin-definition-currency.sh` (monorepo#2847) detects that the runtime is serving a definition
# other than the pinned one. Nothing applies the update, so the drift re-accumulates — monorepo#2856,
# and measured: a 21-day drift cleared by hand on 2026-08-15 was back within 3.4 hours of the next
# plugin rollout, after which 5 of 6 sessions in the drift window ran a superseded skill file.
#
# The obvious fix is the two commands that cleared it by hand:
#     claude plugin marketplace update <marketplace>
#     claude plugin update <plugin>@<marketplace>
#
# That fix is WRONG, and wrong in the dangerous direction. `plugin update` installs the MARKETPLACE
# LATEST — its own `--help` reads "Update a plugin to the latest version", and it exposes no ref or
# version selector. On 2026-08-15 the marketplace tip happened to BE the pin (`564a6a0f`), which is
# the only reason the by-hand run appeared to install the pinned revision. On 2026-08-16 it was not:
# pin `11b241cc` (4.3.4) against an upstream `main` already at `73109ad9` (4.3.6). Wired into
# pre-flight as-is, those two commands would install definitions this consumer has never reviewed,
# on every dispatch, silently. Stale-install drift at least runs a PREVIOUSLY REVIEWED definition;
# this would run one nobody has read. The cure would be worse than the disease.
#
# So the contract here is: refresh the marketplace, then apply the update ONLY when what it would
# install for THIS plugin is EXACTLY the pinned definition — the marketplace tip is the pin, or the
# plugin's marketplace entry and source subtree are identical at both and the subtree holds only
# regular files (monorepo#3197). When it is not, change nothing and say why — a consumer gitlink and
# an upstream plugin that have diverged is a real, reportable condition (it tells the engineer the
# gitlink needs bumping), not something to paper over by installing the tip.
#
# It never edits the plugin cache. The cache is read-only evidence; every mutation here goes through
# the runtime's own control plane, which is what AGENTS.md authorises.
#
# Usage: plugin-definition-refresh.sh [--repo-root DIR] [--plugins-root DIR]
#                                     [--adopted-ref COMMIT | --gitlink SHA]
#                                     [--marketplace NAME]
#                                     [--plugin-id ID] [--submodule-path PATH]
#                                     [--cli PATH] [--verify-cmd PATH] [--dry-run] [--quiet]
#
# --verify-cmd names the post-apply check (default: .claude/scripts/plugin-definition-currency.sh).
# --adopted-ref takes the full consumer commit printed by the currency check. Its pin and runtime
# file list stay bound to that commit through verification (monorepo#3977); an unreadable commit
# is UNKNOWN before any runtime change. Without it, --gitlink or the working tree's HEAD supplies
# only the plugin pin, and verification uses the working tree's runtime file list.
# The verifier receives --repo-root, --plugins-root, --plugin-id, --plugin-name, --submodule-path,
# and either --adopted-ref or --gitlink, bound to this run's target. Its exit status IS the verdict:
# 0 verified, 2 UNKNOWN (preserved, never folded into 1), anything else NOT-ON-PIN.
#
# Exit 0  the runtime install is now pinned, and that was VERIFIED after the apply — the WHOLE installed
#         plugin directory equals the gated revision's tree, file for file by blob identity, and the
#         independent currency check agrees — never by `plugin update`'s own exit status, which can
#         report success having repaired nothing, or having installed something else. NOTE: `plugin update` requires a restart, so exit 0 still
#         never means THIS run used the new definition.
#      1  the install is NOT on the pin. Either the marketplace could not supply the pinned definition
#         of this plugin (nothing was changed; the differing entry or files are named), or the
#         apply ran and the install is not the gated revision: `plugin update` refreshes the
#         marketplace from its remote before installing, so it can install a revision published
#         after the gate. That is DETECTED here, not prevented — the ungated revision is then
#         already installed, the differing files are named, and the run must report it. Also when
#         the post-apply currency check still does not report CURRENT. The reason is named.
#      2  UNKNOWN — no verdict was produced: usage error, no CLI, unreadable pin or marketplace, a
#         pinned revision present in neither the marketplace clone nor the consumer's submodule, a
#         marketplace/plugin-id marketplace mismatch, a concurrent run holding the lock, a
#         marketplace worktree whose BYTES do not provably match the gated revision, a marketplace
#         clone that moved after the gate approved it or during the apply, an apply whose result
#         could not be compared with the gated tree or whose verification command is unavailable,
#         or --dry-run (a simulation asserts nothing).
#
# Exit 2 is deliberately not exit 1 and never exit 0: "I could not check" is a third answer, and
# collapsing it into either of the verdicts is how a currency control becomes decoration.
set -euo pipefail

REPO_ROOT=""
PLUGINS_ROOT=""
GITLINK=""
GITLINK_SET=0
ADOPTED_REF=""
ADOPTED_REF_SET=0
ADOPTED_COMMIT=""
MARKETPLACE="devantler-plugins"
PLUGIN_ID="agentic-engineering@devantler-plugins"
SUBMODULE_PATH="libraries/agent-plugins"
CLI="${CLAUDE_CLI:-}"
VERIFY_CMD="${PLUGIN_REFRESH_VERIFY:-}"
DRY_RUN=0
QUIET=0
# How many registry backups to retain. Overridable so the suite can drive the prune with a small
# bound instead of writing eleven files.
PLUGIN_REFRESH_BACKUP_KEEP="${PLUGIN_REFRESH_BACKUP_KEEP:-10}"

die() {
  printf 'plugin-definition-refresh: %s\n' "$*" >&2
  exit 2
}
# `shift 2` on a lone trailing flag returns 1, and under `set -e` that would exit with 1 — the code
# that means "not on the pin". A typo must never produce an evidence-free verdict.
need() { [ "$1" -ge 2 ] || die "missing value for $2"; }
say() { [ "$QUIET" -eq 1 ] || printf '%s\n' "$*"; }

while [ $# -gt 0 ]; do
  case "$1" in
  --repo-root)
    need $# "$1"
    REPO_ROOT="$2"
    shift 2
    ;;
  --plugins-root)
    need $# "$1"
    PLUGINS_ROOT="$2"
    shift 2
    ;;
  --gitlink)
    need $# "$1"
    GITLINK="$2"
    GITLINK_SET=1
    shift 2
    ;;
  --adopted-ref)
    need $# "$1"
    ADOPTED_REF="$2"
    ADOPTED_REF_SET=1
    shift 2
    ;;
  --marketplace)
    need $# "$1"
    MARKETPLACE="$2"
    shift 2
    ;;
  --plugin-id)
    need $# "$1"
    PLUGIN_ID="$2"
    shift 2
    ;;
  --submodule-path)
    need $# "$1"
    SUBMODULE_PATH="$2"
    shift 2
    ;;
  --cli)
    need $# "$1"
    CLI="$2"
    shift 2
    ;;
  --verify-cmd)
    need $# "$1"
    VERIFY_CMD="$2"
    shift 2
    ;;
  --dry-run)
    DRY_RUN=1
    shift
    ;;
  --quiet)
    QUIET=1
    shift
    ;;
  # Derived, not a hardcoded line count: the header grew past the old `1,44p` and `--help` began
  # truncating mid-sentence, dropping the entire exit-code contract — the most important part of it.
  -h | --help)
    sed -n '1,/^set -euo pipefail/{/^set -euo pipefail/!p;}' "$0"
    exit 0
    ;;
  *) die "unknown argument: $1" ;;
  esac
done

command -v git >/dev/null 2>&1 || die "git is required"

# $HOME is read only where it is actually needed, and an unset one is UNKNOWN there. Expanding it
# unconditionally aborts under `set -u` with exit 1 — the code that means "not on the pin" — for a run
# that named everything it needs through --plugins-root or $CLAUDE_CONFIG_DIR and --cli.
if [ -z "$PLUGINS_ROOT" ]; then
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    PLUGINS_ROOT="$CLAUDE_CONFIG_DIR/plugins"
  elif [ -n "${HOME:-}" ]; then
    PLUGINS_ROOT="$HOME/.claude/plugins"
  else
    die "cannot locate the runtime plugins directory: none of --plugins-root, \$CLAUDE_CONFIG_DIR and \$HOME is set — UNKNOWN, not a verdict"
  fi
fi

# ── the gate must bind the clone we READ to the plugin the CLI UPDATES ─────────
# `--marketplace` selects the clone whose HEAD becomes `candidate`, while `--plugin-id` names what
# `plugin update` installs. Left independent, `--marketplace staging` would refresh and gate on the
# staging clone while the default id still installed `…@devantler-plugins` — the gate would pass
# against one marketplace and the install would come from another, which is precisely the fail-open
# this script exists to prevent. The qualified id therefore MUST name the same marketplace.
case "$PLUGIN_ID" in
*@*) [ "${PLUGIN_ID##*@}" = "$MARKETPLACE" ] || die "plugin id '$PLUGIN_ID' names marketplace '${PLUGIN_ID##*@}' but --marketplace is '$MARKETPLACE' — refusing to gate on one marketplace and install from another" ;;
*) die "plugin id '$PLUGIN_ID' is not marketplace-qualified (expected '<plugin>@$MARKETPLACE')" ;;
esac

# ── the CLI ────────────────────────────────────────────────────────────────────
# Resolved dynamically, never from a baked-in path. The by-hand invocation that worked on
# 2026-08-15 named a literal `claude-code/<version>/` directory; hardcoding that would break
# silently on the next runtime upgrade — the same unbounded-staleness class this script closes.
# The suite asserts the absence of such a literal over the WHOLE file, comments included, because
# a version pinned in prose is how the next reader learns to pin one in code.
cli_source="--cli or \$CLAUDE_CLI"
if [ -z "$CLI" ]; then
  CLI="$(command -v claude 2>/dev/null || true)"
  cli_source="PATH"
fi
bundle_base=""
bundle_versions=""
if [ -z "$CLI" ]; then
  [ -n "${HOME:-}" ] ||
    die "cannot resolve an executable claude CLI: none named by --cli or \$CLAUDE_CLI, none on PATH, and \$HOME is unset so the app bundle cannot be located — UNKNOWN, not a verdict"
  bundle_base="$HOME/Library/Application Support/Claude/claude-code"
  # The app-bundled binary is not on PATH on this host. Pick the highest version present, by
  # version sort rather than mtime — a reinstall can touch an older directory last.
  #
  # A version directory holds the bundle in one of two layouts: directly, or inside a build
  # directory, which is what current releases install. Looking only for the first made this fallback
  # find nothing on the very host it was written for, so every unattended run ended UNKNOWN
  # (monorepo#3783). Build names carry no order, so when one version holds several the most recently
  # installed is taken: they are builds of one release, and the verdict below never depends on which
  # of them drove the control plane.
  cli_source="the app bundle"
  # `-x` alone is true for a DIRECTORY: one named `claude` in the newest build would be "resolved",
  # end the search before an older valid build was tried, and then fail at its first use. A CLI is a
  # regular executable file.
  if [ -d "$bundle_base" ]; then
    # Guarded: under `set -e` and `pipefail` an unreadable directory would otherwise exit with `ls`'s
    # own status, and 1 here means "not on the pin".
    # shellcheck disable=SC2012 # The folder names are version numbers.
    bundle_versions="$(ls -1 "$bundle_base" 2>/dev/null | sort -t. -k1,1nr -k2,2nr -k3,3nr)" ||
      bundle_versions=""
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      cand="$bundle_base/$v/claude.app/Contents/MacOS/claude"
      if [ -f "$cand" ] && [ -x "$cand" ]; then
        CLI="$cand"
        break
      fi
      builds="$(ls -1t "$bundle_base/$v" 2>/dev/null)" || builds=""
      while IFS= read -r b; do
        [ -n "$b" ] || continue
        cand="$bundle_base/$v/$b/claude.app/Contents/MacOS/claude"
        if [ -f "$cand" ] && [ -x "$cand" ]; then
          CLI="$cand"
          break
        fi
      done <<<"$builds"
      [ -z "$CLI" ] || break
    done <<<"$bundle_versions"
  fi
fi
# Say exactly what was tried. "The app bundle" alone hid that only one of its layouts was searched,
# which is what made the missing layout look like a missing install.
if [ -z "$CLI" ]; then
  bundle_seen="$(printf '%s' "$bundle_versions" | tr '\n' ' ')"
  die "cannot resolve an executable claude CLI: none named by --cli or \$CLAUDE_CLI, none on PATH, and none in the app bundle under '$bundle_base' (tried <version>/claude.app/Contents/MacOS/claude and <version>/<build>/claude.app/Contents/MacOS/claude; version directories seen: ${bundle_seen:-none}) — UNKNOWN, not a verdict"
fi
{ [ -f "$CLI" ] && [ -x "$CLI" ]; } || die "cannot resolve an executable claude CLI: '$CLI' (from $cli_source) is not an executable file — UNKNOWN, not a verdict"

# ── the PINNED revision ────────────────────────────────────────────────────────
if [ -z "$REPO_ROOT" ]; then
  REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not inside a git repository"
fi
[ -d "$REPO_ROOT" ] || die "repo root does not exist: $REPO_ROOT"

pin_revision=HEAD
if [ "$ADOPTED_REF_SET" -eq 1 ]; then
  [ "$GITLINK_SET" -eq 0 ] || die "--adopted-ref and --gitlink are mutually exclusive"
  [[ "$ADOPTED_REF" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] ||
    die "--adopted-ref requires a full consumer commit ID printed by the currency check"
  adopted_type="$(git -C "$REPO_ROOT" --no-replace-objects cat-file -t "$ADOPTED_REF" 2>/dev/null)" ||
    die "cannot read the adopted consumer revision $ADOPTED_REF"
  [ "$adopted_type" = commit ] || die "the adopted consumer revision is not a commit: $ADOPTED_REF"
  ADOPTED_COMMIT="$ADOPTED_REF"
  pin_revision="$ADOPTED_COMMIT"
fi

if [ -z "$GITLINK" ]; then
  # `--no-replace-objects` is load-bearing, exactly as in AGENTS.md *Git safety*: a refs/replace
  # entry for HEAD makes `HEAD:<path>` resolve THROUGH the replacement while `git rev-parse HEAD`
  # still prints the expected commit — so the gate below would faithfully compare against, and then
  # install, an unreviewed revision. That is a fail-open on the one value everything here trusts.
  #
  # Read the entry MODE, not just the object id. `HEAD:<path>` resolves for ANY tracked path: a
  # regular file yields a blob id and a directory yields a tree id. Both are non-empty, so an
  # emptiness check passes them through, and neither can ever equal a commit id — so the pin gate
  # below reports NOT-ON-PIN and exits 1. That is a fabricated verdict produced by what is actually
  # a configuration error (a mistyped --submodule-path), and the header contract puts that class at
  # exit 2. Requiring mode 160000 is what keeps "I could not check" from being answered as "not on
  # the pin".
  pin_entry="$(git --no-replace-objects -C "$REPO_ROOT" ls-tree "$pin_revision" -- "$SUBMODULE_PATH" 2>/dev/null)" ||
    die "cannot read the tree entry for '$SUBMODULE_PATH' at $pin_revision in $REPO_ROOT"
  [ -n "$pin_entry" ] || die "no entry for '$SUBMODULE_PATH' at $pin_revision — cannot establish the pinned revision"
  pin_mode="${pin_entry%% *}"
  [ "$pin_mode" = "160000" ] || die "'$SUBMODULE_PATH' is not a submodule at $pin_revision (tree entry mode $pin_mode, expected 160000) — cannot establish a pinned revision"
  pin_rest="${pin_entry#* }"
  pin_rest="${pin_rest#* }"
  GITLINK="${pin_rest%%$'\t'*}"
fi
[ -n "$GITLINK" ] || die "no gitlink for '$SUBMODULE_PATH' at HEAD — cannot establish the pinned revision"
# A full object id, never a revision expression: the gate below resolves the pin inside the
# marketplace clone, where `HEAD` or a branch name would compare the marketplace with itself.
case "$GITLINK" in
*[!0-9a-f]*) die "the pin '$GITLINK' is not a full object id — refusing a revision expression" ;;
esac
[ "${#GITLINK}" -eq 40 ] || [ "${#GITLINK}" -eq 64 ] ||
  die "the pin '$GITLINK' is not a full object id — refusing an abbreviated or malformed one"

# DERIVED, never passed in. An overridable directory is a decoy vector: a caller could point this at
# a checkout that happens to equal the pin while both CLI commands still select the runtime
# marketplace by name, so the gate would pass against one tree and `plugin update` would install from
# another. The only way to be sure the tree we inspect is the tree the CLI acts on is to compute it
# from the same two values the CLI uses.
MARKETPLACE_DIR="$PLUGINS_ROOT/marketplaces/$MARKETPLACE"
[ -d "$MARKETPLACE_DIR" ] || die "marketplace clone not found: $MARKETPLACE_DIR"

say "pinned revision ......... $GITLINK"

# ── serialize refresh → read → apply against overlapping runs ──────────────────
# The gate is a time-of-check/time-of-use pair: this run reads `candidate` from the shared clone,
# then installs from it. Both machine-local lanes dispatch hourly and 46% of runs exceed the hour,
# so a sibling refreshing the SAME clone between those two steps would have this run install a
# revision it never gated on — the exact fail-open the gate exists to close. `mkdir` is the atomic
# primitive here; a lock file written with `>` is not.
#
# The lock covers this script's own runs and nothing else. The runtime's own marketplace auto-update
# does not take it, so every read after the gate is bound to `candidate` and HEAD is read again
# immediately before the apply.
LOCK=""
# Scratch space for the install comparison; removed on every exit path by the same trap as the lock.
WORK=""
# Release only a lock this process still OWNS. A blind rmdir lets a run that overran its lock delete
# a SIBLING's replacement on the way out, which would hand a third run the section while the sibling
# believes it holds it.
# shellcheck disable=SC2329 # Invoked indirectly by the traps.
release_lock() {
  if [ -n "$WORK" ]; then
    rm -rf "$WORK"
    WORK=""
  fi
  if [ -n "$LOCK" ] && [ "$(cat "$LOCK/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -f "$LOCK/pid"
    rmdir "$LOCK" 2>/dev/null || true
  fi
  LOCK=""
}
# Bash 3.2 reports a `set -u` abort to an EXIT trap as status 0, and the trap's own successful
# cleanup then becomes the script's status. Completion is recorded explicitly, so reaching the end is
# the only way a zero status leaves this script; an abort reports UNKNOWN (monorepo#3414).
plugin_definition_refresh_finished=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
plugin_definition_refresh_cleanup() {
  local rc=$?
  release_lock
  if [ "$plugin_definition_refresh_finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "plugin-definition-refresh: aborted before finishing; reporting UNKNOWN rather than a clean pass" >&2
    rc=2
  fi
  exit "$rc"
}
# INT/TERM must TERMINATE, not just clean up. A handler that returns normally resumes the script at
# the point of interruption — so releasing the lock here and falling through would carry on into the
# candidate check and `plugin update` with the lock already surrendered, which is precisely the
# unserialized apply the lock exists to prevent. Exit instead and let the EXIT trap do the cleanup.
trap plugin_definition_refresh_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$DRY_RUN" -eq 0 ]; then
  lockdir="$PLUGINS_ROOT/.plugin-definition-refresh.lock"
  # A crashed run must not park the lock forever (the stale-marker lesson from the worktree claim),
  # but AGE IS THE WRONG TEST: a refresh that legitimately runs longer than the threshold would have
  # its lock reaped by a sibling, putting two runs in the section at once — the precise failure the
  # lock exists to prevent, now triggered by the reaper itself. Reap on OWNER LIVENESS instead. The
  # lock is runtime-local and both machine-local lanes run on this host, so a pid is meaningful here.
  if [ -d "$lockdir" ]; then
    owner="$(cat "$lockdir/pid" 2>/dev/null || true)"
    if [ -n "$owner" ]; then
      # Ownership published: liveness decides. CLAIM the stale lock before removing it — a blind
      # `rmdir` lets two runs both observe the dead owner, both remove, and the slower one delete the
      # FASTER one's freshly created lock, so both proceed. `mv` onto a unique name is a rename(2):
      # exactly one racer can succeed, and only that one is entitled to reap.
      if ! kill -0 "$owner" 2>/dev/null; then
        stale="$lockdir.stale.$$"
        if mv "$lockdir" "$stale" 2>/dev/null; then
          say "reaped a lock ........... owner $owner is not running"
          rm -rf "$stale"
        fi
      fi
    else
      # No pid yet. `mkdir` is atomic but publishing the pid is a separate step, so a rival that
      # reads the lock in that window would see no owner — treating THAT as abandoned lets it delete
      # a live lock and put two runs in the section. A genuine holder publishes within milliseconds,
      # so an ownerless lock is acquisition-in-progress until a short grace has passed; only after
      # that is it debris from a run that died between the two steps.
      if [ -n "$(find "$lockdir" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
        stale="$lockdir.stale.$$"
        if mv "$lockdir" "$stale" 2>/dev/null; then
          say "reaped a lock ........... no owner published after the grace period"
          rm -rf "$stale"
        fi
      fi
    fi
  fi
  lock_wait="${PLUGIN_REFRESH_LOCK_WAIT:-30}"
  tries=0
  until mkdir "$lockdir" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -ge "$lock_wait" ] && die "another plugin-definition-refresh holds $lockdir after ${lock_wait}s — UNKNOWN, not a verdict"
    sleep 1
  done
  LOCK="$lockdir"
  printf '%s\n' "$$" >"$lockdir/pid" || die "cannot record lock ownership in $lockdir"
fi

# ── refresh the marketplace clone, THEN read what an update would install ──────
# Order matters and is asserted by the suite. The clone is its own staleness surface: on 2026-08-15
# it was two days behind, so `plugin update` alone would have landed 4.1.7 against a pinned 4.3.3 —
# a plausible-looking version that is still not the pin.
if [ "$DRY_RUN" -eq 1 ]; then
  say "dry-run ................. skipping 'plugin marketplace update'"
else
  "$CLI" plugin marketplace update "$MARKETPLACE" >/dev/null 2>&1 ||
    die "'plugin marketplace update $MARKETPLACE' failed — cannot establish what an update would install"
fi

candidate="$(git -C "$MARKETPLACE_DIR" rev-parse HEAD 2>/dev/null)" ||
  die "cannot read the marketplace clone HEAD: $MARKETPLACE_DIR"
say "marketplace would install $candidate"

# ── the gate ───────────────────────────────────────────────────────────────────
# What must hold is that `plugin update` installs the REVIEWED bytes of THIS plugin. It installs the
# marketplace latest, so when that is not the pin, the plugin's marketplace entry and its whole source
# subtree must be identical at both revisions — compared by tree identity, never by a version string.
# Comparing the whole repository instead let an unrelated plugin's release block every repair
# (monorepo#3197), while any change to this plugin's entry or subtree still refuses.
PLUGIN_NAME="${PLUGIN_ID%@*}"
if [ "$candidate" != "$GITLINK" ] && [ "$DRY_RUN" -eq 0 ]; then
  command -v jq >/dev/null 2>&1 || die "jq is required to compare the '$PLUGIN_NAME' marketplace entry across revisions"
  # The runtime's marketplace clone is shallow, so it rarely holds the pin; the consumer's submodule
  # is the reviewed source and does. `-e .git` first: `git -C` on an uninitialised submodule path
  # resolves to the PARENT repository.
  #
  # A per-run worktree leaves that submodule unpopulated, which made this UNKNOWN on nearly every
  # scheduled run (monorepo#4934: 39 of 134 Claude sessions in one day). The superproject's shared
  # submodule store under its common git dir still holds the pin; `submodule-init.sh` borrows
  # objects from it. It is read only as a git dir (`--git-dir`), never through `-C`, so a
  # `core.worktree` in its config is never followed. Objects are content-addressed and every read
  # keeps `--no-replace-objects`, so this adds a source of the SAME pinned bytes, not a new trust.
  GITDIR_REPO=""
  common_dir="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common_dir=""
  if [ -n "$common_dir" ] && [ -d "$common_dir/modules/$SUBMODULE_PATH/objects" ]; then
    GITDIR_REPO="$common_dir/modules/$SUBMODULE_PATH"
  fi
  git_in() {
    local r="$1"
    shift
    if [ -n "$GITDIR_REPO" ] && [ "$r" = "$GITDIR_REPO" ]; then git --git-dir="$r" "$@"; else git -C "$r" "$@"; fi
  }
  pin_repo=""
  for repo in "$MARKETPLACE_DIR" "$REPO_ROOT/$SUBMODULE_PATH" "$GITDIR_REPO"; do
    [ -n "$repo" ] || continue
    if [ "$repo" = "$GITDIR_REPO" ] || [ -e "$repo/.git" ]; then
      if git_in "$repo" --no-replace-objects cat-file -e "$GITLINK^{commit}" 2>/dev/null; then
        pin_repo="$repo"
        break
      fi
    fi
  done
  [ -n "$pin_repo" ] || die "the pinned revision $GITLINK is in neither the marketplace clone, $REPO_ROOT/$SUBMODULE_PATH nor the superproject's shared submodule store — cannot compare the '$PLUGIN_NAME' subtree (populate it with .claude/scripts/submodule-init.sh $SUBMODULE_PATH)"
  say "pin read from ........... $pin_repo"
  # One entry, with its version removed: the version may move while the definitions do not. Every
  # other field (source, inline components) can change what is installed, so it must match.
  entry_at() {
    git_in "$1" --no-replace-objects show "$2:.claude-plugin/marketplace.json" 2>/dev/null |
      jq -cS --arg n "$PLUGIN_NAME" '[.plugins[]? | select(.name == $n)] | if length == 1 then .[0] | del(.version) else length end' 2>/dev/null
  }
  pin_entry="$(entry_at "$pin_repo" "$GITLINK")" || die "cannot read the marketplace manifest at the pin $GITLINK"
  head_entry="$(entry_at "$MARKETPLACE_DIR" "$candidate")" || die "cannot read the marketplace manifest at $candidate"
  case "$pin_entry" in
  \{*) ;;
  *) die "the marketplace manifest at the pin lists '$PLUGIN_NAME' ${pin_entry:-an unreadable number of} times, not once — cannot establish its reviewed source" ;;
  esac
  case "$head_entry" in
  \{* | 0) ;;
  *) die "the marketplace manifest at $candidate lists '$PLUGIN_NAME' ${head_entry:-an unreadable number of} times — cannot tell which one would install" ;;
  esac
  source_path="$(printf '%s' "$pin_entry" | jq -r '.source | strings')" || source_path=""
  case "$source_path" in
  ./?*)
    source_path="${source_path#./}"
    source_path="${source_path%/}"
    ;;
  *) die "the '$PLUGIN_NAME' entry's source is not a path inside the marketplace — cannot compare its subtree" ;;
  esac
  case "/$source_path/" in
  */../* | */./* | *//* | *[:*?[\\]*) die "the '$PLUGIN_NAME' entry's source '$source_path' is not a plain relative path" ;;
  esac
  # The subtree's own entry at a revision: prints "<type> <id>", prints nothing when the path is
  # absent, and fails only when a read fails. An absent or non-directory subtree is a difference
  # (exit 1); a failed read, including an object missing from the clone, is UNKNOWN (exit 2).
  subtree_at() {
    local entry rest kind id
    entry="$(git_in "$1" --literal-pathspecs --no-replace-objects ls-tree "$2" -- "$source_path" 2>/dev/null)" || return 1
    [ -n "$entry" ] || return 0
    case "$entry" in *$'\n'*) return 1 ;; esac
    rest="${entry#* }"
    kind="${rest%% *}"
    rest="${rest#* }"
    id="${rest%%$'\t'*}"
    if [ "$kind" != commit ]; then
      git_in "$1" --no-replace-objects cat-file -e "$id" 2>/dev/null || return 1
    fi
    printf '%s %s' "$kind" "$id"
  }
  pin_sub="$(subtree_at "$pin_repo" "$GITLINK")" || die "cannot read the '$PLUGIN_NAME' subtree '$source_path' at the pin $GITLINK"
  case "$pin_sub" in
  tree\ *) pin_tree="${pin_sub#tree }" ;;
  *) die "the '$PLUGIN_NAME' source '$source_path' is not a directory at the pin $GITLINK — cannot establish its reviewed definition" ;;
  esac
  head_sub="$(subtree_at "$MARKETPLACE_DIR" "$candidate")" || die "cannot read the '$PLUGIN_NAME' subtree '$source_path' at $candidate"
  head_tree=""
  case "$head_sub" in tree\ *) head_tree="${head_sub#tree }" ;; esac
  # Tree identity covers a symlink's TEXT and a submodule's commit, not the bytes the runtime
  # copies: Claude Code dereferences a link that resolves elsewhere in the marketplace. So an
  # identical subtree proves the install only when it holds nothing but regular files.
  linked=""
  if [ "$head_entry" = "$pin_entry" ] && [ "$head_tree" = "$pin_tree" ]; then
    listing="$(git_in "$pin_repo" --no-replace-objects ls-tree -r "$pin_tree" 2>/dev/null)" ||
      die "cannot list the '$PLUGIN_NAME' subtree at the pin $GITLINK"
    linked="$(printf '%s\n' "$listing" | awk -F'\t' '$1 !~ /^100(644|755) blob / && NF { print $2 }')"
  fi
  if [ "$head_entry" = "$pin_entry" ] && [ "$head_tree" = "$pin_tree" ] && [ -z "$linked" ]; then
    say "target subtree .......... $source_path is identical at $candidate and the pin (tree $pin_tree)"
  else
    say ""
    say "NOT-ON-PIN — refusing to apply, nothing changed."
    say "  The marketplace carries $candidate; this consumer pins $GITLINK, and what it would install"
    if [ -n "$linked" ]; then
      say "  for '$PLUGIN_NAME' cannot be proven from its subtree, which links outside itself or to a"
      say "  submodule — only the exact pin can be applied:"
      printf '%s\n' "$linked" | sed "s|^|    $source_path/|" | while IFS= read -r line; do say "$line"; done
    else
      say "  for '$PLUGIN_NAME' differs from the reviewed definition:"
    fi
    if [ "$head_entry" = 0 ]; then
      say "    the marketplace no longer lists '$PLUGIN_NAME'"
    elif [ "$head_entry" != "$pin_entry" ]; then
      say "    its marketplace entry"
    fi
    if [ -z "$head_tree" ]; then
      say "    $source_path is absent or not a directory at $candidate"
    elif [ "$head_tree" != "$pin_tree" ]; then
      # Naming the files is reporting only; the tree identities above are the verdict.
      {
        git_in "$pin_repo" --literal-pathspecs --no-replace-objects ls-tree -r "$GITLINK" -- "$source_path" 2>/dev/null || true
        git -C "$MARKETPLACE_DIR" --literal-pathspecs --no-replace-objects ls-tree -r "$candidate" -- "$source_path" 2>/dev/null || true
      } | sort | uniq -u | cut -f2- | sort -u | sed 's/^/    /' | while IFS= read -r line; do say "$line"; done
    fi
    say "  'plugin update' installs the marketplace LATEST and has no ref selector, so applying it"
    say "  here would install a revision this deployment has not reviewed. That is worse than the"
    say "  stale install it would replace, which at least runs a previously reviewed definition."
    say "  To resolve: bump the '$SUBMODULE_PATH' gitlink to the revision you intend to run, through"
    say "  the normal reviewed rollout, then re-run this. Until then, follow the reviewed definition"
    say "  at the pinned gitlink per AGENTS.md and report the drift."
    exit 1
  fi
fi
if [ "$candidate" != "$GITLINK" ] && [ "$DRY_RUN" -eq 1 ]; then
  # A dry run skipped the refresh, so this comparison is against a possibly STALE clone. An actual
  # refresh might bring it exactly to the pin, so the simulation has not established that the
  # marketplace cannot supply it — emitting NOT-ON-PIN here would be a false verdict pointing the
  # caller at a gitlink bump it may not need. Same reason the dry-run success path returns 2.
  say ""
  say "dry-run ................. clone is at $candidate, pin is $GITLINK — but the refresh was"
  say "                          skipped, so this is NOT evidence the marketplace lacks the pin."
  say "dry-run ................. exiting 2 (no verdict)."
  exit 2
fi

# ── the gated revision carries the reviewed definition; now prove the worktree BYTES are it ─────
# `rev-parse HEAD` answers "which commit is checked out", which is a weaker claim than "these are
# the reviewed bytes" — the same gap AGENTS.md documents for reading the pinned submodule. A
# non-conflicting tracked modification, an assume-unchanged/skip-worktree entry, or a clean/smudge
# filter all leave HEAD equal to the pin while the files `plugin update` actually copies differ. The
# gate would then install unreviewed definitions and report success, which is the exact fail-open
# this script exists to close, one level down.
#
# The bytes are compared against `candidate` — the revision the gate approved — never against the
# live `HEAD`. The clone is shared with the runtime, whose own marketplace auto-update takes no lock
# of ours: started by any other session on this host it can move the clone after the gate, and a
# worktree compared against the HEAD it just moved to always matches (monorepo#3783).
dirty="$(git -C "$MARKETPLACE_DIR" status --porcelain 2>/dev/null)" ||
  die "cannot read the marketplace worktree status: $MARKETPLACE_DIR"
[ -z "$dirty" ] || die "marketplace worktree is not clean at $candidate — refusing to install bytes that differ from the reviewed commit"

hidden="$(git -C "$MARKETPLACE_DIR" ls-files -v 2>/dev/null | awk '$1 ~ /^[a-z]$/ || $1 == "S"')" ||
  die "cannot read the marketplace index flags: $MARKETPLACE_DIR"
[ -z "$hidden" ] || die "marketplace index hides a modification (assume-unchanged/skip-worktree) — status cannot be trusted here"

# `--no-filters` bypasses the clean stage, so a smudge/clean filter cannot launder the comparison.
bytes_unknown=0
bytes_differ=0
# `-z` (NUL-delimited, with the mode) rather than `--name-only`: the latter C-quotes any name that is
# not plain ASCII, so `hash-object` cannot resolve it and a perfectly clean marketplace would refuse.
# The output must NOT go through command substitution, which strips NUL bytes — stream it via a file.
tree_list="$(mktemp)" || die "cannot create a temporary file for the marketplace tree listing"
git -C "$MARKETPLACE_DIR" --no-replace-objects ls-tree -r -z "$candidate" >"$tree_list" ||
  {
    rm -f "$tree_list"
    die "cannot enumerate the marketplace tree at $candidate"
  }
while IFS= read -r -d '' entry; do
  [ -n "$entry" ] || continue
  # entry is "<mode> <type> <object>\t<path>"
  mode="${entry%% *}"
  # A gitlink is a directory, not a blob: it cannot be byte-hashed, and hashing it would make a clean
  # pinned marketplace refuse. Submodule content is covered by the clean-worktree check above.
  [ "$mode" = "160000" ] && continue
  f="${entry#*$'\t'}"
  [ -n "$f" ] || continue
  want="$(git -C "$MARKETPLACE_DIR" --no-replace-objects rev-parse "$candidate:$f" 2>/dev/null)" || {
    bytes_unknown=$((bytes_unknown + 1))
    continue
  }
  if [ "$mode" = "120000" ]; then
    # A symlink's blob holds the TARGET PATH as text, but `hash-object` on the link follows it and
    # hashes the target FILE's contents — so the two never match and a clean marketplace containing
    # any symlink would refuse. Hash the link text instead, which keeps symlinks covered rather than
    # exempting them.
    # `perl`'s readlink returns the target EXACTLY. The shell form `printf '%s' "$(readlink …)"`
    # cannot: command substitution strips every trailing newline, so a target ending in one would
    # hash differently from its blob and refuse a clean marketplace.
    # Name the missing interpreter instead of folding it into `bytes_unknown`. Without this, an
    # absent `perl` makes EVERY symlink entry unverifiable, and the run refuses a perfectly clean
    # pinned marketplace with "could not be byte-verified" — a message naming the wrong cause, with
    # no path from it to the real one. That is the same wedge class as the gitlink and symlink
    # defects above: the guard, not the drift, blocks every future refresh.
    command -v perl >/dev/null 2>&1 ||
      die "perl is required to verify symlink entries (mode 120000) and is not on PATH — install perl or the byte check cannot run"
    got="$(perl -e 'my $t = readlink($ARGV[0]); exit 1 unless defined $t; print $t' "$MARKETPLACE_DIR/$f" 2>/dev/null | git -C "$MARKETPLACE_DIR" hash-object --stdin 2>/dev/null)" || {
      bytes_unknown=$((bytes_unknown + 1))
      continue
    }
  else
    got="$(git -C "$MARKETPLACE_DIR" hash-object --no-filters -- "$f" 2>/dev/null)" || {
      bytes_unknown=$((bytes_unknown + 1))
      continue
    }
  fi
  { [ -n "$want" ] && [ -n "$got" ]; } || {
    bytes_unknown=$((bytes_unknown + 1))
    continue
  }
  [ "$want" = "$got" ] || bytes_differ=$((bytes_differ + 1))
done <"$tree_list"
rm -f "$tree_list"
[ "$bytes_differ" -eq 0 ] || die "$bytes_differ marketplace file(s) differ from the blobs of the gated revision $candidate — refusing to install"
[ "$bytes_unknown" -eq 0 ] || die "$bytes_unknown marketplace file(s) could not be byte-verified — unproven is not proven, refusing to install"
say "marketplace bytes ....... verified against $candidate"

# ── apply ──────────────────────────────────────────────────────────────────────
registry="$PLUGINS_ROOT/installed_plugins.json"
if [ "$DRY_RUN" -eq 1 ]; then
  # A simulation determines nothing about the install, and exit 0 is defined as "the runtime install
  # IS on the pin". Returning 0 here would let a pre-flight caller read a dry run as a cleared drift.
  say "dry-run ................. marketplace carries the pin; would apply 'plugin update $PLUGIN_ID'"
  say "dry-run ................. exiting 2 (no verdict) — a simulation never asserts the install state"
  exit 2
fi

# ── what the apply must install: the gated revision's WHOLE plugin tree ────────
# Resolved BEFORE anything is mutated, so a run that could not later tell what was installed never
# applies in the first place. The expected side is every entry under the plugin's source path at
# `candidate`; the installed side is compared with it after the apply, file for file.
command -v jq >/dev/null 2>&1 || die "jq is required to locate the '$PLUGIN_NAME' source in the marketplace manifest and its install in the registry"
WORK="$(mktemp -d)" || die "cannot create a temporary directory for the install comparison"
inst_source="$(git -C "$MARKETPLACE_DIR" --no-replace-objects show "$candidate:.claude-plugin/marketplace.json" 2>/dev/null |
  jq -r --arg n "$PLUGIN_NAME" '[.plugins[]? | select(.name == $n)] | if length == 1 then (.[0].source | strings) else empty end' 2>/dev/null)" ||
  die "cannot read the '$PLUGIN_NAME' entry of the marketplace manifest at $candidate"
case "$inst_source" in
./?*)
  inst_source="${inst_source#./}"
  inst_source="${inst_source%/}"
  ;;
*) die "the '$PLUGIN_NAME' entry at $candidate is not listed exactly once with a source path inside the marketplace — the install could not be compared with it, refusing to apply" ;;
esac
case "/$inst_source/" in
*/../* | */./* | *//* | *[:*?[\\]*) die "the '$PLUGIN_NAME' entry's source '$inst_source' is not a plain relative path" ;;
esac
expected_list="$WORK/expected"
git -C "$MARKETPLACE_DIR" --literal-pathspecs --no-replace-objects ls-tree -r -z "$candidate" -- "$inst_source" >"$expected_list" ||
  die "cannot enumerate the '$PLUGIN_NAME' tree '$inst_source' at $candidate"
[ -s "$expected_list" ] || die "the '$PLUGIN_NAME' tree '$inst_source' holds no files at $candidate — nothing an install could be compared with"

# A runtime-local mutation is backed up BEFORE it happens, to a timestamped copy naming the reason.
# The registry is not version-controlled, so an unbacked change is a one-way edit.
if [ -r "$registry" ]; then
  backup="$registry.bak-$(date -u +%Y%m%dT%H%M%SZ)-plugin-definition-refresh"
  cp "$registry" "$backup" || die "could not back up the runtime plugin registry: $registry"
  # Bounded retention. Two lanes dispatch hourly, so an unbounded set grows forever while nothing
  # ever reads the old copies. The name embeds a UTC ISO-8601 basic timestamp, so a lexical sort IS
  # chronological. Only this script's own suffix is matched, never an unrelated neighbour.
  #
  # Pruning is hygiene and must NEVER change the verdict — a currency control that fails because it
  # could not delete an old backup would be exactly the guard-wedges-the-run class fixed above —
  # hence the trailing `|| true`.
  # shellcheck disable=SC2012 # The pattern allows only this script's own backup names.
  ls -1 "$registry".bak-*-plugin-definition-refresh 2>/dev/null |
    sort -r |
    tail -n +"$((PLUGIN_REFRESH_BACKUP_KEEP + 1))" |
    while IFS= read -r stale; do [ -n "$stale" ] && rm -f "$stale"; done || true
  say "backed up ............... $backup"
fi

# ── the clone must STILL be the revision that was gated ────────────────────────
# Everything above was established for `candidate`. The lock serialises only this script's own runs,
# so the last thing before the apply is to read HEAD again: a clone that already moved since the gate
# is a revision this run never approved. That is UNKNOWN, not a verdict — nothing was installed, and
# nothing was learned about the install.
#
# THIS DOES NOT BOUND WHAT THE APPLY INSTALLS, and nothing placed before the apply can. `plugin
# update` does not install from the clone as this script last saw it: it refreshes the marketplace
# from its remote first (skipping that only when the marketplace was updated moments ago) and
# replaces the clone when the remote has moved. Upstream can therefore publish between the gate and
# the install, and the CLI then installs a revision nobody here gated. The re-read only narrows that
# window; it is the comparison AFTER the apply, below, that keeps such an install from being reported
# as success. That is detection after the fact, never prevention.
head_now="$(git -C "$MARKETPLACE_DIR" rev-parse HEAD 2>/dev/null)" ||
  die "cannot re-read the marketplace clone HEAD before applying: $MARKETPLACE_DIR"
[ "$head_now" = "$candidate" ] ||
  die "the marketplace clone moved from $candidate to $head_now after the gate — refusing to apply a revision this run never gated on"

# Which installs to update. Without `--scope`, `plugin update` updates only this checkout's record,
# but a new session's record is seeded from the USER-scope record, so a pin bump reached one worktree
# and every later session started on the old plugin (monorepo#4959). So the user scope is updated
# first when it has a record, then this checkout's own project or local scope when it has one.
# Other worktrees' records are never touched from here. With neither, or an unreadable registry, the
# unscoped update runs as before; the comparison below decides the verdict either way.
update_scopes="$(jq -r --arg id "$PLUGIN_ID" --arg root "$REPO_ROOT" '
  [.plugins[$id][]? | select(type == "object")] as $r
  | (if any($r[]; .scope == null or .scope == "user") then "user" else empty end),
    ([$r[] | select((.scope == "project" or .scope == "local")
        and ((.projectPath // "") | sub("/+$"; "")) == ($root | sub("/+$"; "")))
      | .scope] | unique | .[])
' "$registry" 2>/dev/null)" || update_scopes=""
# The CLI resolves a project or local scope from its working directory, so it runs from REPO_ROOT,
# the checkout whose record was selected, whatever directory this script was started from. A
# relative CLI path is made absolute first, or the change of directory would resolve it elsewhere.
case "$CLI" in /*) : ;; */*) CLI="$PWD/$CLI" ;; esac
if [ -z "$update_scopes" ]; then
  (cd "$REPO_ROOT" && "$CLI" plugin update "$PLUGIN_ID") >/dev/null 2>&1 ||
    die "'plugin update $PLUGIN_ID' failed after the gate passed — install state is unchanged or partial; re-run and check plugin-definition-currency.sh"
else
  while IFS= read -r scope; do
    (cd "$REPO_ROOT" && "$CLI" plugin update "$PLUGIN_ID" --scope "$scope") >/dev/null 2>&1 ||
      die "'plugin update $PLUGIN_ID --scope $scope' failed after the gate passed — install state is unchanged or partial; re-run and check plugin-definition-currency.sh"
  done <<<"$update_scopes"
fi

# ── what was ACTUALLY installed must be the gated revision's plugin tree ───────
# The CLI may by now have installed a revision other than `candidate` (see above), and this script
# cannot undo that: it never edits the plugin cache, and the CLI has no way to install a chosen
# revision. What it can do is refuse to call the result a success. The currency check further down
# compares only the agent and skill definitions and the declared runtime assets; a hook, a command, an
# MCP configuration, the plugin manifest or any other file is outside it. So the WHOLE installed
# directory is compared here with the gated tree, in both directions and by blob identity: a file
# that is missing, changed or extra anywhere is an install that is NOT the gated revision (exit 1),
# and the run must report it. Modes are not compared, only bytes.
head_after="$(git -C "$MARKETPLACE_DIR" rev-parse HEAD 2>/dev/null)" || head_after="unreadable"
# Only the install that applies to THIS checkout is compared, by the same rule the currency check
# uses (monorepo#4835, #4873): this checkout's project- or local-scope record, else the user-scope
# record (a record with no scope is read as user scope). Identical paths are one path. The registry
# keeps one project-scope record per session worktree, and records for removed worktrees stay
# behind: 326 records naming 6 directories on 2026-11-11. Walking all of them held the lock for over
# 15 minutes and compared stale installs this checkout never loads, so every apply read as NOT the
# gated revision (monorepo#4957). Two distinct paths in the deciding tier are still UNKNOWN.
install_paths="$(jq -r --arg id "$PLUGIN_ID" --arg root "$REPO_ROOT" '
  [.plugins[$id][]?
    | select(type == "object" and (.installPath | type) == "string" and (.installPath | length) > 0)]
  | ([.[] | select((.scope == "project" or .scope == "local")
        and ((.projectPath // "") | sub("/+$"; "")) == ($root | sub("/+$"; "")))
      | .installPath] | unique) as $project
  | ([.[] | select(.scope == null or .scope == "user") | .installPath] | unique) as $user
  | (if ($project | length) > 0 then $project else $user end)
  | if length > 1 then "AMBIGUOUS \(length)" else .[] end
' "$registry" 2>/dev/null)" || install_paths=""
# When the apply also updated the user scope (monorepo#4959), that install is checked as well — the
# whole-tree comparison and the currency check below — because new sessions inherit it, so an
# ungated or incomplete user install must not go unreported behind a correct checkout install. An
# updated user scope with no usable install path, or with two, is UNKNOWN.
user_install=""
if grep -qx user <<<"$update_scopes"; then
  user_install="$(jq -r --arg id "$PLUGIN_ID" '
    [.plugins[$id][]?
      | select(type == "object" and (.scope == null or .scope == "user")
          and (.installPath | type) == "string" and (.installPath | length) > 0)
      | .installPath] | unique
    | if length == 1 then .[0] elif length == 0 then "NONE" else "AMBIGUOUS \(length)" end
  ' "$registry" 2>/dev/null)" || user_install="NONE"
  case "$user_install" in
  NONE | "")
    say ""
    say "APPLIED, BUT UNVERIFIED — the user scope of '$PLUGIN_ID' was updated, but the registry"
    say "  '$registry' names no usable user install to compare with $candidate. The apply happened;"
    say "  the verdict is UNKNOWN, never 0."
    exit 2
    ;;
  "AMBIGUOUS "*) install_paths="$user_install" ;;
  *)
    case "$install_paths" in
    "AMBIGUOUS "*) : ;;
    *) install_paths="$(printf '%s\n%s\n' "$install_paths" "$user_install" | awk 'NF && !seen[$0]++')" ;;
    esac
    ;;
  esac
fi
case "$install_paths" in
"AMBIGUOUS "*)
  say ""
  say "APPLIED, BUT UNVERIFIED — the registry '$registry' names ${install_paths#AMBIGUOUS } distinct installs"
  say "  of '$PLUGIN_ID' that apply to $REPO_ROOT, so this run cannot tell which one to compare with"
  say "  $candidate. The apply happened; the verdict is UNKNOWN, never 0."
  exit 2
  ;;
esac
if [ -z "$install_paths" ]; then
  say ""
  say "APPLIED, BUT UNVERIFIED — the registry '$registry' names no install of '$PLUGIN_ID', so this"
  say "  run cannot compare what was installed with $candidate. The apply happened; the verdict is"
  say "  UNKNOWN, never 0."
  exit 2
fi
tree_diffs="$WORK/diffs"
expected_paths="$WORK/expected-paths"
installed_list="$WORK/installed"
: >"$tree_diffs" || die "cannot record the install comparison in $WORK"
tree_unknown=0
tree_files=0
while IFS= read -r inst; do
  [ -n "$inst" ] || continue
  inst="${inst%/}"
  if [ -L "$inst" ] || [ ! -d "$inst" ]; then
    printf 'missing  %s (the install directory itself)\n' "$inst" >>"$tree_diffs"
    continue
  fi
  : >"$expected_paths"
  # Every file of the gated tree must be installed with the gated bytes.
  while IFS= read -r -d '' entry; do
    [ -n "$entry" ] || continue
    # entry is "<mode> <type> <object>\t<path>"
    mode="${entry%% *}"
    want="${entry#* }"
    want="${want#* }"
    want="${want%%$'\t'*}"
    rel="${entry#*$'\t'}"
    rel="${rel#"$inst_source"/}"
    # The expected paths are matched line by line below, so a name holding a newline cannot be
    # represented there. Unproven is not proven.
    case "$rel" in *$'\n'*)
      tree_unknown=$((tree_unknown + 1))
      continue
      ;;
    esac
    printf '%s\n' "$rel" >>"$expected_paths"
    case "$mode" in
    100644 | 100755)
      if [ -L "$inst/$rel" ] || [ ! -f "$inst/$rel" ]; then
        printf 'missing  %s\n' "$rel" >>"$tree_diffs"
        continue
      fi
      got="$(git hash-object --no-filters -- "$inst/$rel" 2>/dev/null)" || {
        tree_unknown=$((tree_unknown + 1))
        continue
      }
      ;;
    120000)
      # The runtime may copy a link as a link or as the file it resolves to. Only the first can be
      # checked against the link's own blob; the second is left unproven rather than guessed at.
      [ -L "$inst/$rel" ] || {
        tree_unknown=$((tree_unknown + 1))
        continue
      }
      command -v perl >/dev/null 2>&1 || {
        tree_unknown=$((tree_unknown + 1))
        continue
      }
      got="$(perl -e 'my $t = readlink($ARGV[0]); exit 1 unless defined $t; print $t' "$inst/$rel" 2>/dev/null | git hash-object --stdin 2>/dev/null)" || {
        tree_unknown=$((tree_unknown + 1))
        continue
      }
      ;;
    *)
      # A submodule entry has no blob to compare an installed directory with.
      tree_unknown=$((tree_unknown + 1))
      continue
      ;;
    esac
    if [ "$got" = "$want" ]; then tree_files=$((tree_files + 1)); else printf 'changed  %s\n' "$rel" >>"$tree_diffs"; fi
  done <"$expected_list"
  # And nothing may be installed that the gated tree does not hold. Directories are not listed: an
  # empty one carries nothing, and a populated one is reported through its files.
  if ! find "$inst" -mindepth 1 ! -type d -print0 >"$installed_list" 2>/dev/null; then
    tree_unknown=$((tree_unknown + 1))
    continue
  fi
  while IFS= read -r -d '' p; do
    rel="${p#"$inst"/}"
    # THE ONLY ALLOWANCE. The runtime writes two bookkeeping markers of its own at the TOP of an
    # install directory, which no repository tree contains: `.in_use` (a directory recording the
    # sessions using this copy) and `.orphaned_at` (a file stamped on a superseded copy). Measured on
    # the agent host's real installs, where they are the only entries absent from the plugin's tree.
    # Neither is a component the runtime loads. Matched at the top level only — the same names any
    # deeper are ordinary extra files.
    case "$rel" in .in_use | .in_use/* | .orphaned_at) continue ;; esac
    case "$rel" in *$'\n'*)
      printf 'extra    %s\n' "$(printf '%s' "$rel" | tr '\n' '?')" >>"$tree_diffs"
      continue
      ;;
    esac
    grep -Fxq -- "$rel" "$expected_paths" && grc=0 || grc=$?
    case "$grc" in
    0) : ;;
    1) printf 'extra    %s\n' "$rel" >>"$tree_diffs" ;;
    *) tree_unknown=$((tree_unknown + 1)) ;;
    esac
  done <"$installed_list"
done <<<"$install_paths"
if [ -s "$tree_diffs" ]; then
  diff_count="$(wc -l <"$tree_diffs" | tr -d ' ')"
  say ""
  say "APPLIED, BUT NOT THE GATED REVISION — $diff_count installed file(s) differ from '$inst_source' at"
  say "  $candidate, the revision this run approved (the marketplace clone is now at $head_after):"
  sed -n '1,10p' "$tree_diffs" | while IFS= read -r line; do say "    $line"; done
  [ "$diff_count" -le 10 ] || say "    … and $((diff_count - 10)) more"
  say "  'plugin update' refreshes the marketplace from its remote before installing, so it can install"
  say "  a revision published after the gate. THE UNGATED REVISION IS INSTALLED and is served from the"
  say "  next dispatch; this script cannot undo that. Report it, follow the reviewed definition at the"
  say "  pinned gitlink $GITLINK per AGENTS.md, and re-run this once the pin and upstream agree."
  exit 1
fi
if [ "$tree_unknown" -ne 0 ]; then
  say ""
  say "APPLIED, BUT UNVERIFIED — $tree_unknown installed entr(ies) could not be compared with"
  say "  '$inst_source' at $candidate (an unreadable file, a link the runtime resolved, or a submodule)."
  say "  The apply happened; unproven is not proven, so the verdict is UNKNOWN, never 0."
  exit 2
fi
if [ "$head_after" != "$candidate" ]; then
  say ""
  say "APPLIED, BUT THE MARKETPLACE MOVED — the installed files match '$inst_source' at $candidate, but"
  say "  the clone went from $candidate to $head_after during the apply. The marketplace entry the"
  say "  runtime now reads was never gated by this run, so the verdict is UNKNOWN, never 0. Re-run this."
  exit 2
fi
say "installed tree .......... $tree_files file(s) identical to $inst_source at $candidate"

# ── the CLI's exit 0 is NOT proof the install now matches the pin ──────────────
# `plugin update` can report success having repaired nothing — most reachably when the registry
# already advertises the pinned version while the installed definition bytes were modified or
# deleted, which is byte-level drift the version string cannot see. Treating the CLI's status as the
# verdict would let exactly that drift persist indefinitely while this script reported it fixed.
# So the verdict also needs an independent blob-identity check, not just the tool we just ran. The
# whole-tree comparison above proves the install is the gated revision; this proves it is the PIN,
# read from the consumer's own submodule rather than from the marketplace clone.
[ -n "$VERIFY_CMD" ] || VERIFY_CMD="$REPO_ROOT/.claude/scripts/plugin-definition-currency.sh"
if [ ! -x "$VERIFY_CMD" ]; then
  say ""
  say "APPLIED, BUT UNVERIFIED — '$VERIFY_CMD' is not executable, so this run cannot assert that the"
  say "  install now matches $GITLINK. The apply happened; the verdict is UNKNOWN, never 0."
  exit 2
fi
# Pass the gated target explicitly — including the RESOLVED pin and submodule path. The verifier
# resolves its own defaults otherwise, so under `--gitlink`/`--submodule-path` it would check a
# different revision than the one that passed this run's gate and could report a correct install as
# drifted. Same bind-the-target defect the marketplace/plugin-id check closes above.
# The plugin NAME is derived from the qualified id rather than left at the verifier's default:
# under a `--plugin-id` override the verifier would otherwise locate the selected plugin's install
# but compare it against the DEFAULT plugin's pinned subtree — a false verdict either way, and one
# that could even validate coincidentally matching files. PLUGIN_NAME is derived above, at the gate.
verify_pin=(--gitlink "$GITLINK")
if [ -n "$ADOPTED_COMMIT" ]; then verify_pin=(--adopted-ref "$ADOPTED_COMMIT"); fi
# This checkout's install first, then the updated user install, named with --installed, which the
# currency check also verifies for file modes the whole-tree comparison above does not compare.
verify_targets=("")
[ -z "$user_install" ] || verify_targets+=("$user_install")
for verify_target in "${verify_targets[@]}"; do
  verify_extra=()
  [ -z "$verify_target" ] || verify_extra=(--installed "$verify_target")
  "$VERIFY_CMD" --repo-root "$REPO_ROOT" --plugins-root "$PLUGINS_ROOT" --plugin-id "$PLUGIN_ID" \
    --plugin-name "$PLUGIN_NAME" "${verify_pin[@]}" --submodule-path "$SUBMODULE_PATH" ${verify_extra[@]+"${verify_extra[@]}"} >/dev/null 2>&1 && vrc=0 || vrc=$?
  # `if ! cmd` would collapse the verifier's own UNKNOWN into the drift branch, turning "I could not
  # check" into "the install is not on the pin" — the exact conflation this script's own exit contract
  # forbids, and it would point the caller at the wrong remedy.
  case "$vrc" in
  0) : ;;
  2)
    say ""
    say "APPLIED, BUT VERIFICATION IS UNKNOWN — the post-apply check could not determine the state."
    say "  The apply happened; nothing here asserts whether the install is on $GITLINK."
    say "  Re-run plugin-definition-currency.sh directly for the reason."
    exit 2
    ;;
  *)
    say ""
    say "APPLIED, BUT STILL NOT ON THE PIN — the post-apply currency check does not report CURRENT."
    say "  'plugin update' exited 0 without bringing the install to $GITLINK, so the drift persists."
    say "  Re-run plugin-definition-currency.sh for the per-file detail and report it."
    [ -z "$verify_target" ] || say "  The install that failed is the user-scope install new sessions inherit: $verify_target"
    exit 1
    ;;
  esac
done

say ""
say "APPLIED — the runtime install now points at the pinned revision $GITLINK."
say "  verified by ............. $VERIFY_CMD"
if command -v jq >/dev/null 2>&1 && [ -r "$registry" ]; then
  # This is a REPORTING nicety and must never change the verdict. A malformed registry makes `jq`
  # exit non-zero; under `set -e` + `pipefail` that aborted the script AFTER a successful apply and
  # BEFORE the declared `exit 0`, reporting a completed apply as a failure. Select inside `jq`
  # (no `head` stage, so no SIGPIPE either) and swallow the status explicitly.
  now="$(jq -r --arg id "$PLUGIN_ID" 'first(.plugins[$id][]?.gitCommitSha // empty) // empty' "$registry" 2>/dev/null || true)"
  if [ -n "$now" ]; then say "  registry now records ... $now"; fi
fi
say "  ⚠️  'plugin update' requires a RESTART to take effect. THIS run keeps executing the"
say "      definition it booted with; the pinned copy is served from the next dispatch onward."
say "      Do not read this exit 0 as 'this run used the new definition' — that would be the same"
say "      fail-open as the drift itself. Verify with plugin-definition-currency.sh next dispatch."
plugin_definition_refresh_finished=1
exit 0
