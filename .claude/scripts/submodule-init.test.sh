#!/usr/bin/env bash
#
# Self-test for submodule-init.sh — proves the worktree-isolation guard DETECTS
# a stray core.worktree that collapses a submodule onto another checkout (the
# fail-open the #2164 review caught across three rounds), that a clean tree
# passes, that repair clears the stray key and pins it per-worktree, that a
# inactive submodule is skipped without a false alarm, and that all of this
# holds when the tool is invoked from a linked superproject worktree (the
# documented agent execution model, where the submodule gitdir lives under
# .git/worktrees/<wt>/modules/<path>).
#
# Fixtures are throwaway local `git init` repos wired as file:// submodules — no
# network, no real submodules touched. Run in CI so a refactor that re-opens the
# fail-open is caught here, not by a silent cross-session collision in a
# production run (the exact problem submodule-init.sh exists to prevent).
#
# Measured at just over 300 seconds on the macOS runner.
# test-timeout-seconds: 900
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
helper="$here/submodule-init.sh"
tmp="$(mktemp -d)"
test_run_finished=0
# bash 3.2 can report a set -e abort inside an EXIT trap as exit 0, so require completion.
on_test_exit() {
  local status=$?
  chmod -R u+rwx "$tmp" 2>/dev/null
  rm -rf "$tmp"
  if [ "${test_run_finished}" != 1 ]; then
    echo "submodule-init.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_test_exit EXIT

# Hermetic git environment: the host's real system/global config must not affect
# fixtures, and file:// submodules need protocol.file.allow (default-denied since
# the CVE-2022-39253 hardening) — set once in the throwaway global config so the
# script's own internal `git submodule update --init` inherits it too.
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main
git config --file "$GIT_CONFIG_GLOBAL" user.email "test@example.com"
git config --file "$GIT_CONFIG_GLOBAL" user.name "submodule-init self-test"
git config --file "$GIT_CONFIG_GLOBAL" protocol.file.allow always

fail=0

report() {
  local name="$1" ok="$2" detail="${3:-}"
  if [[ "$ok" == "yes" ]]; then
    echo "PASS: $name"
  else
    echo "FAIL: $name${detail:+ — $detail}"
    fail=1
  fi
}

# Physical (symlink-resolved) path — the script compares trees with `pwd -P`
# (/tmp vs /private/tmp on macOS, /var/folders symlinks), so the test must too.
real_dir() { (cd "$1" 2>/dev/null && pwd -P); }

has_submodule_pin() {
  local root=$1 expected pin
  expected=$(real_dir "$root/sub") || return 1
  [[ -n "$expected" ]] || return 1
  pin=$(git config -f "$root/.git/modules/sub/config.worktree" --get-all core.worktree) || return 1
  [[ "$pin" == "$expected" ]]
}

# Build a superproject with one submodule. Use a relative URL by default.
# Borrowing tests need file:// to exercise Git's object transfer protocol.
mk_super() {
  local root="$1" url=../remote-sub
  mkdir -p "$root"
  git init -q "$root/remote-sub"
  (
    cd "$root/remote-sub"
    echo seed >file.txt
    git add file.txt
    git commit -q -m init
  )
  if [[ ${2:-} == file ]]; then
    url="file://$(real_dir "$root/remote-sub")"
  fi
  git init -q "$root/super"
  (
    cd "$root/super"
    echo root >root.txt
    git add root.txt
    git commit -q -m init
    git submodule add -q "$url" sub
    git commit -q -m "add sub"
  )
}

# 1. Clean tree: --check passes and reports the submodule isolated.
c1="$tmp/c1"
mk_super "$c1"
out="$(cd "$c1/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "clean tree: --check exits 0" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
report "clean tree: reports the submodule isolated" \
  "$(grep -q 'sub — isolated' <<<"$out" && echo yes || echo no)" "$out"

# 2. THE fail-open regression: a stray core.worktree pointing at ANOTHER valid
#    checkout must fail --check and NAME the colliding checkout. An earlier
#    version silently dropped this exact case from the sweep and exited 0.
c2="$tmp/c2"
mk_super "$c2"
collider="$c2/collider"
git init -q "$collider"
(
  cd "$collider"
  echo x >y.txt
  git add y.txt
  git commit -q -m collider
)
git config -f "$c2/super/.git/modules/sub/config" core.worktree "$(real_dir "$collider")"
out="$(cd "$c2/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "collision: --check exits 1, a finding (#3627)" "$([[ $rc -eq 1 ]] && echo yes || echo no)" "$out"
report "collision: reports ISOLATION BROKEN" \
  "$(grep -q 'ISOLATION BROKEN' <<<"$out" && echo yes || echo no)" "$out"
report "collision: names the colliding checkout" \
  "$(grep -q 'collider' <<<"$out" && echo yes || echo no)" "$out"

# 3. Repair: `submodule-init.sh <path>` clears the stray shared key, pins
#    core.worktree per-worktree to the submodule's OWN path, and the re-probe
#    passes.
out="$(cd "$c2/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "repair: exits 0" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
report "repair: removes the stray shared core.worktree" \
  "$([[ -z "$(git config -f "$c2/super/.git/modules/sub/config" core.worktree 2>/dev/null || true)" ]] &&
    echo yes || echo no)"
report "repair: pins core.worktree per-worktree to the submodule's own path" \
  "$(has_submodule_pin "$c2/super" && echo yes || echo no)"
report "repair: a missing checkout and an unset pin do not match" \
  "$(has_submodule_pin "$tmp/missing" && echo no || echo yes)"
out="$(cd "$c2/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "repair: --check passes afterwards" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"

# 4. Inactive submodule: skipped by --check with no false alarm, while the
#    populated one is still probed.
c4="$tmp/c4"
mk_super "$c4"
(
  cd "$c4/super"
  git submodule add -q ../remote-sub sub2
  git commit -q -m "add sub2"
  git submodule deinit -f sub2 >/dev/null 2>&1
)
out="$(cd "$c4/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "deinit: --check exits 0" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
report "deinit: does not probe the inactive submodule" \
  "$(grep -q 'sub2' <<<"$out" && echo no || echo yes)" "$out"
report "deinit: still probes the populated submodule" \
  "$(grep -q 'sub — isolated' <<<"$out" && echo yes || echo no)" "$out"

# 5. Linked superproject worktree (the agent execution model): init+repair+probe
#    and --check both hold when the submodule gitdir lives under
#    .git/worktrees/<wt>/modules/<path>.
c5="$tmp/c5"
mk_super "$c5"
git -C "$c5/super" worktree add -q "$c5/super-wt" -b wt
out="$(cd "$c5/super-wt" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "linked worktree: init+repair+probe exits 0" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
gitdir="$(cd "$c5/super-wt/sub" && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
report "linked worktree: submodule gitdir lives under the worktree admin dir" \
  "$([[ "$gitdir" == *"/worktrees/"*"/modules/sub" ]] && echo yes || echo no)" "$gitdir"
out="$(cd "$c5/super-wt" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "linked worktree: --check passes" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"

# Cleanup is scoped to the probe's own admin entry (#2460), and `module_dir` resolves differently in
# this layout (.git/worktrees/<wt>/modules/<path>) — so prove the scoped removal lands in the RIGHT
# place here too, or repeated runs would silently accumulate entries the old repo-wide prune used to
# sweep. Several runs, because a single one cannot show accumulation.
for _ in 1 2 3; do (cd "$c5/super-wt" && "$helper" --check >/dev/null 2>&1) || true; done
c5_git_dir="$(cd "$c5/super-wt/sub" && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
shopt -s nullglob
c5_left=("$c5_git_dir/worktrees"/probe-iso-*)
shopt -u nullglob
report "linked worktree: repeated --check leaves no probe admin entries (scoped cleanup)" \
  "$([[ ${#c5_left[@]} -eq 0 ]] && echo yes || echo no)" "git dir=$c5_git_dir leftover=${c5_left[*]:-none}"

# 6. Path comparison is by filesystem IDENTITY, not by spelling (#2457). The live defect was a
#    worktree recorded as `.Codex/…` and reported by git as `.codex/…` — one inode on a
#    case-insensitive volume, string-compared unequal, reported as ISOLATION BROKEN on a tree that
#    was fine. Case-folding is only reachable on a case-insensitive filesystem, so the portable proof
#    uses a SYMLINK alias: two spellings, one inode. Under the old `[ "$got" != "$want" ]` the alias
#    case fails; the negative controls below are what keep the fix from being a blanket "equal".
real="$tmp/c6-real"
mkdir -p "$real"
alias_link="$tmp/c6-alias"
ln -s "$real" "$alias_link"
other="$tmp/c6-other"
mkdir -p "$other"

# Sourcing must be side-effect-free (the guard sits above every top-level side effect), so it needs no
# fixture repo and must not move or kill the caller's shell.
same_dir_rc() (
  # shellcheck source=/dev/null
  . "$helper" >/dev/null 2>&1
  same_dir "$1" "$2"
)

# PRECONDITION, not a nicety: `same_dir_rc` runs in a subshell, so if sourcing failed to define
# `same_dir` at all, command-not-found exits non-zero and every "compare UNEQUAL" assertion below
# would report PASS against nothing. Pin that the helper is really there first.
# shellcheck source=/dev/null
(. "$helper" >/dev/null 2>&1 && declare -f same_dir >/dev/null) && ok=yes || ok=no
report "same_dir: helper is defined when the script is sourced (guards the controls below)" "$ok"

same_dir_rc "$real" "$alias_link" && ok=yes || ok=no
report "same_dir: two spellings of ONE directory compare equal (symlink alias)" "$ok" \
  "real=$real alias=$alias_link"

same_dir_rc "$real" "$other" && ok=no || ok=yes
report "same_dir: genuinely different directories compare UNEQUAL (negative control)" "$ok" \
  "real=$real other=$other"

same_dir_rc "" "$real" && ok=no || ok=yes
report "same_dir: fails closed on one empty path" "$ok"

# THE fail-open the emptiness guard exists for, and the only line in the diff that changes a reachable
# outcome: `[ "" = "" ]` is TRUE, so without the guard two empty paths compare as "the same directory"
# and an unverifiable worktree is reported isolated. The one-empty case above passes either way
# (`[ -e "" ]` catches it), so it does NOT cover this.
same_dir_rc "" "" && ok=no || ok=yes
report "same_dir: fails closed when BOTH paths are empty (the pre-existing fail-open)" "$ok"

same_dir_rc "$real" "$tmp/c6-does-not-exist" && ok=no || ok=yes
report "same_dir: fails closed on a non-existent path" "$ok"

# The case variant that actually bit, end-to-end — only meaningful where the filesystem folds case,
# so probe for that rather than assuming the platform.
case_dir="$tmp/c6-Case-Probe"
mkdir -p "$case_dir"
if [[ -d "$tmp/c6-case-probe" ]]; then
  same_dir_rc "$case_dir" "$tmp/c6-case-probe" && ok=yes || ok=no
  report "same_dir: case-only difference compares equal on a case-insensitive filesystem" "$ok" \
    "$case_dir vs $tmp/c6-case-probe"
else
  echo "SKIP: case-only comparison — filesystem is case-sensitive (covered by the symlink case above)"
fi

# 7. #2460 — an UNVERIFIABLE linked worktree must fail --check CLOSED, and the check must not destroy
#    the evidence it reads. `probe` used to run a repository-wide `git worktree prune` BEFORE
#    `check_existing_worktrees`; prune drops the admin entry of any worktree that is missing OR merely
#    unverifiable, so the sweep found nothing and reported `isolated ✓` on a colliding tree.
#    The fixture makes the worktree UNSEARCHABLE (chmod 0400): `-d` still passes, so the entry is not
#    skipped as "missing", while both `cd` and `git -C` fail — i.e. genuinely unverifiable. Nothing was
#    read, so it is UNKNOWN (exit 2), not a confirmed break (#3725) — but never a pass.
c7="$tmp/c7"
mk_super "$c7"
live_wt="$c7/live-wt"
git -C "$c7/super/sub" worktree add -q --detach "$live_wt"
wt_admin="$c7/super/.git/modules/sub/worktrees"
chmod 0400 "$live_wt"
# The EXIT handler restores permissions first, so its `rm -rf "$tmp"` can actually remove the fixture.

# PRECONDITION: if the platform lets us read the dir anyway (running as root, or a filesystem that
# ignores the mode), the case under test never arises and the assertions below would pass vacuously.
if (cd "$live_wt") 2>/dev/null; then
  echo "SKIP: #2460 end-to-end — this platform can still enter a 0400 directory (vacuous otherwise)"
else
  out="$(cd "$c7/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
  report "unverifiable worktree: --check exits 2, UNKNOWN (fails closed, #3725)" \
    "$([[ $rc -eq 2 ]] && echo yes || echo no)" "rc=$rc $out"
  report "unverifiable worktree: reports ISOLATION UNKNOWN and names it" \
    "$(grep -q 'ISOLATION UNKNOWN' <<<"$out" && grep -q 'live-wt' <<<"$out" && echo yes || echo no)" "$out"
  report "unverifiable worktree: never reports the submodule isolated" \
    "$(grep -q 'sub — isolated' <<<"$out" && echo no || echo yes)" "$out"
  # The evidence-destruction half: the sibling's admin entry must SURVIVE the check.
  report "unverifiable worktree: the sibling's admin entry survives --check (not pruned)" \
    "$([[ -e "$wt_admin/live-wt" ]] && echo yes || echo no)" "$(ls "$wt_admin" 2>&1)"
fi

# 8. NEGATIVE CONTROL for 7 — the fix must not simply disable cleanup. On a clean tree, --check still
#    removes its OWN probe entry, leaving no `probe-iso-*` admin dir behind.
c8="$tmp/c8"
mk_super "$c8"
out="$(cd "$c8/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "cleanup: clean tree still passes --check" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
# A fully-cleaned tree may leave no `worktrees` dir at all, so `find` on a missing path must not abort
# the suite under `set -Eeuo pipefail` — glob instead, and count with no pipeline.
shopt -s nullglob
leftover_admin=("$c8/super/.git/modules/sub/worktrees"/probe-iso-*)
leftover_tree=("$c8/super/sub"/probe-iso-*)
shopt -u nullglob
report "cleanup: --check removes its own probe admin entry (no probe-iso-* left)" \
  "$([[ ${#leftover_admin[@]} -eq 0 ]] && echo yes || echo no)" "leftover=${leftover_admin[*]:-none}"
report "cleanup: --check leaves no probe worktree directory behind" \
  "$([[ ${#leftover_tree[@]} -eq 0 ]] && echo yes || echo no)" "leftover=${leftover_tree[*]:-none}"
# POSITIVE precondition: the two assertions above are pure ABSENCE checks, so they also pass when the
# helper never ran at all (a non-executable script leaves no probe dirs either). Pin that it ran.
report "cleanup: the probe actually ran (guards the absence assertions above)" \
  "$(grep -q 'sub — isolated' <<<"$out" && echo yes || echo no)" "$out"

# 9. #2460 follow-up — the probe self-exclusion must match THIS probe's admin dir by IDENTITY, never
#    by a path substring. Moving the sweep before cleanup promoted that filter from dead code into the
#    sweep's only self-exclusion, so an over-broad match became a live fail-open: a genuinely
#    unverifiable sibling whose path merely CONTAINS `/probe-iso-` was skipped and the submodule
#    reported isolated ✓.
c9="$tmp/c9"
mk_super "$c9"
mkdir -p "$c9/probe-iso-experiments"
c9_wt="$c9/probe-iso-experiments/live-wt"
git -C "$c9/super/sub" worktree add -q --detach "$c9_wt"
chmod 0400 "$c9_wt"
if (cd "$c9_wt") 2>/dev/null; then
  echo "SKIP: #2460 self-exclusion — this platform can still enter a 0400 directory (vacuous otherwise)"
else
  out="$(cd "$c9/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
  report "probe self-exclusion: an unverifiable sibling under a 'probe-iso-*' PATH still fails --check (exit 2)" \
    "$([[ $rc -eq 2 ]] && echo yes || echo no)" "rc=$rc $out"
  report "probe self-exclusion: it is reported, not silently skipped" \
    "$(grep -q 'ISOLATION UNKNOWN' <<<"$out" && echo yes || echo no)" "$out"
fi

# 10. The scoped removal must stand on its own. `worktree remove` normally deletes the admin entry, so
#     with it succeeding the new scoped `rm` is unobservable and a mutation test cannot see it. Force
#     `git worktree remove` to fail with a PATH shim, leaving the scoped rm as the only cleanup path.
#     Also pins that a PRE-EXISTING sibling entry survives and still works — the harm that removing by
#     NAME (rather than by resolved admin dir) would cause when git counter-appends on a collision.
c10="$tmp/c10"
mk_super "$c10"
c10_sib="$c10/sibling-wt"
git -C "$c10/super/sub" worktree add -q --detach "$c10_sib"
shim="$tmp/shim"
mkdir -p "$shim"
real_git="$(command -v git)"
cat >"$shim/git" <<EOF
#!/usr/bin/env bash
# Fail ONLY 'worktree remove'; everything else passes through untouched.
for a in "\$@"; do [[ "\$a" == "remove" ]] && seen_remove=1; [[ "\$a" == "worktree" ]] && seen_wt=1; done
if [[ -n "\${seen_wt:-}" && -n "\${seen_remove:-}" ]]; then exit 1; fi
exec "$real_git" "\$@"
EOF
chmod +x "$shim/git"
out="$(cd "$c10/super" && PATH="$shim:$PATH" "$helper" --check 2>&1)" && rc=0 || rc=$?
report "scoped cleanup: --check still passes when 'worktree remove' fails" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
shopt -s nullglob
c10_left=("$c10/super/.git/modules/sub/worktrees"/probe-iso-*)
shopt -u nullglob
report "scoped cleanup: the scoped rm alone removes the probe entry (worktree remove failing)" \
  "$([[ ${#c10_left[@]} -eq 0 ]] && echo yes || echo no)" "leftover=${c10_left[*]:-none}"
report "scoped cleanup: a pre-existing sibling worktree still exists afterwards" \
  "$([[ -e "$c10/super/.git/modules/sub/worktrees/sibling-wt" ]] && echo yes || echo no)"
report "scoped cleanup: that sibling worktree is still FUNCTIONAL (not just present)" \
  "$(git -C "$c10_sib" rev-parse --show-toplevel >/dev/null 2>&1 && echo yes || echo no)"

# 11. #2492 — init mode must FAIL when `git submodule update --init` exits 0 without populating.
#     Observed running from a linked superproject worktree while a sibling worktree already held the
#     submodule: git printed `checked out '<sha>'`, exited 0, left the directory EMPTY, and the script
#     still reported `isolated ✓` with exit 0 — `probe` verifies isolation, not content, so it passes
#     vacuously on an empty tree. Simulated here with the same PATH-shim technique as case 10 so the
#     reproduction is deterministic on every platform rather than depending on that git quirk.
#
#     ⚠️ HONEST LIMIT — the production symptom was a false SUCCESS (`isolated ✓`, exit 0). That exact
#     state could NOT be reproduced hermetically: in a fixture, an empty submodule has no gitdir, so
#     `probe` rejects it on its own and the run already fails without the guard. Two of the four
#     assertions below are therefore non-discriminating and are labelled as such. What IS proven RED
#     is the guard's real contribution — failing AT the init step with an accurate message, instead of
#     continuing into `repair` and emerging with a benign-sounding "nothing to probe". The guard is a
#     fail-closed POST-CONDITION, so it holds whatever made `update --init` no-op; do not weaken it to
#     match only the reproducible half.
c11="$tmp/c11"
mk_super "$c11"
git -C "$c11/super" submodule --quiet deinit -f sub >/dev/null
report "empty-init precondition: the submodule really is empty before the run" \
  "$([[ -z "$(ls -A "$c11/super/sub" 2>/dev/null)" ]] && echo yes || echo no)"
noop_shim="$tmp/shim-noop"
mkdir -p "$noop_shim"
cat >"$noop_shim/git" <<EOF
#!/usr/bin/env bash
# Make ONLY 'submodule update' a silent success; everything else passes through untouched. This is
# exactly the observed failure: exit 0, nothing populated.
for a in "\$@"; do [[ "\$a" == "submodule" ]] && seen_sub=1; [[ "\$a" == "update" ]] && seen_upd=1; done
if [[ -n "\${seen_sub:-}" && -n "\${seen_upd:-}" ]]; then exit 0; fi
exec "$real_git" "\$@"
EOF
chmod +x "$noop_shim/git"
out="$(cd "$c11/super" && PATH="$noop_shim:$PATH" "$helper" sub 2>&1)" && rc=0 || rc=$?
# NON-DISCRIMINATING context (both hold with the guard ablated, because `probe` then rejects the
# empty tree on its own path). Kept because they pin the overall contract, NOT as proof of the guard.
report "empty-init: init mode FAILS when the submodule is still empty afterwards" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "empty-init: it never reports 'isolated ✓' for an empty submodule" \
  "$(grep -q 'isolated ✓' <<<"$out" && echo no || echo yes)" "$out"
# THE discriminating assertion — verified RED with the guard ablated. Without it the run still exits
# non-zero, but only after `repair`, and the message is `not checked out here; nothing to probe`,
# which reads as a benign skip rather than a failed init. The guard fails immediately, at the step
# that actually broke, and says so.
report "empty-init: the failure NAMES the empty submodule (fails at init, not later as a 'skip')" \
  "$(grep -q 'STILL EMPTY' <<<"$out" && echo yes || echo no)" "$out"
# `--check` must be UNCHANGED: an uninitialised submodule is legitimately empty there and is skipped,
# not failed. Without this, the fix above could be "achieved" by failing on every empty submodule.
out="$(cd "$c11/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "empty-init: --check still SKIPS a legitimately inactive submodule" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
# Gitdir-only checkout: `update --init` writes the `.git` link and then no files. The directory is
# not empty, so the STILL EMPTY guard cannot see it, and isolation alone would pass. The pinned
# commit has a tracked file, so a correct checkout would contain it.
c11b="$tmp/c11b"
mk_super "$c11b"
git -C "$c11b/super" submodule --quiet deinit -f sub >/dev/null
gitdir_only_shim="$tmp/shim-gitdir-only"
mkdir -p "$gitdir_only_shim"
cat >"$gitdir_only_shim/git" <<SHIM
#!/usr/bin/env bash
# Run 'submodule update' for real, then strip every checked-out entry except the .git link.
for a in "\$@"; do [[ "\$a" == "submodule" ]] && seen_sub=1; [[ "\$a" == "update" ]] && seen_upd=1; done
"$real_git" "\$@" || exit \$?
if [[ -n "\${seen_sub:-}" && -n "\${seen_upd:-}" ]]; then
  find sub -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
fi
SHIM
chmod +x "$gitdir_only_shim/git"
out="$(cd "$c11b/super" && PATH="$gitdir_only_shim:$PATH" "$helper" sub 2>&1)" && rc=0 || rc=$?
report "gitdir-only init precondition: only the .git link was left" \
  "$([[ "$(ls -A "$c11b/super/sub")" == ".git" ]] && echo yes || echo no)" \
  "$(find "$c11b/super/sub" -mindepth 1 -maxdepth 1 | tr '\n' ' ')"
report "gitdir-only init: fails, names the incomplete checkout, and never reports isolated" \
  "$([[ $rc -ne 0 ]] && grep -q 'INCOMPLETE' <<<"$out" && ! grep -q 'isolated ✓' <<<"$out" && echo yes || echo no)" \
  "rc=$rc $out"
# 12. --advance: move a populated checkout to a newer recorded pin WITHOUT
#    `git submodule update` (which rewrites shared core.worktree). Hermetic
#    fixture: bump the gitlink in the index while leaving the working tree on
#    the old SHA, then advance and assert HEAD + isolation.
c12="$tmp/c12"
mk_super "$c12"
(
  cd "$c12/remote-sub"
  echo next >file.txt
  git add file.txt
  git commit -q -m next
)
new_sha="$(git -C "$c12/remote-sub" rev-parse HEAD)"
old_sha="$(git -C "$c12/super/sub" rev-parse HEAD)"
(
  cd "$c12/super"
  # Record the new pin in the superproject without moving the working tree.
  git update-index --cacheinfo "160000,$new_sha,sub"
  git commit -q -m "bump sub"
)
report "advance fixture: working tree still on old pin before --advance" \
  "$([[ "$(git -C "$c12/super/sub" rev-parse HEAD)" == "$old_sha" ]] && echo yes || echo no)"
# Deliberately NOT fetched here: the script's own target-fetch path (cat-file miss -> fetch) is
# part of what this case exercises. Pre-fetching made `cat-file -e` succeed and skipped it entirely.
report "advance fixture: the target object is absent before --advance" \
  "$(git -C "$c12/super/sub" cat-file -e "${new_sha}^{commit}" 2>/dev/null && echo no || echo yes)"
c12_excludes="$c12/excludes"
printf 'ignored.log\n' >"$c12_excludes"
git -C "$c12/super/sub" config core.excludesFile "$c12_excludes"
echo reusable-cache >"$c12/super/sub/ignored.log"
report "advance ignored-artifact precondition: status stays clean before the transition" \
  "$([[ -z "$(git -C "$c12/super/sub" status --porcelain --untracked-files=all)" ]] && echo yes || echo no)"
out="$(cd "$c12/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance: exits 0" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
report "advance: checkout moved to the recorded pin" \
  "$([[ "$(git -C "$c12/super/sub" rev-parse HEAD)" == "$new_sha" ]] && echo yes || echo no)"
report "advance ignored-artifact: preserves the artifact across the transition" \
  "$([[ "$(cat "$c12/super/sub/ignored.log")" == "reusable-cache" ]] && echo yes || echo no)"
report "advance: does not leave a shared core.worktree" \
  "$([[ -z "$(git config -f "$c12/super/.git/modules/sub/config" core.worktree 2>/dev/null || true)" ]] &&
    echo yes || echo no)"
out="$(cd "$c12/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "advance: --check passes afterwards" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
report "advance already-at-pin ignored precondition: status stays clean" \
  "$([[ -z "$(git -C "$c12/super/sub" status --porcelain --untracked-files=all)" ]] && echo yes || echo no)"
out="$(cd "$c12/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance already-at-pin ignored: exits 0 without a checkout" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance already-at-pin ignored: preserves the ignored artifact" \
  "$([[ "$(cat "$c12/super/sub/ignored.log")" == "reusable-cache" ]] && echo yes || echo no)"

# 13. --advance refuses a dirty working tree.
c13="$tmp/c13"
mk_super "$c13"
echo dirty >>"$c13/super/sub/file.txt"
out="$(cd "$c13/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance dirty: exits non-zero" "$([[ $rc -ne 0 ]] && echo yes || echo no)" "$out"
report "advance dirty: names the dirty-tree refusal" \
  "$(grep -q 'dirty working tree' <<<"$out" && echo yes || echo no)" "$out"

# 14. --advance refuses a checkout that is ahead of the recorded pin.
c14="$tmp/c14"
mk_super "$c14"
pin="$(git -C "$c14/super/sub" rev-parse HEAD)"
(
  cd "$c14/super/sub"
  echo local >extra.txt
  git add extra.txt
  git commit -q -m local-ahead
)
# Superproject gitlink still points at the old pin; checkout is one commit ahead.
report "advance ahead fixture: gitlink still at old pin" \
  "$([[ "$(git -C "$c14/super" rev-parse HEAD:sub)" == "$pin" ]] && echo yes || echo no)"
out="$(cd "$c14/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance ahead: exits non-zero" "$([[ $rc -ne 0 ]] && echo yes || echo no)" "$out"
report "advance ahead: names the ahead-of-pin refusal" \
  "$(grep -q 'ahead of the recorded pin' <<<"$out" && echo yes || echo no)" "$out"

# 15. monorepo#2694 — a registered submodule that is NON-EMPTY but NOT INITIALISED (no `.git`) must
#     never make `repair` write into the SUPERPROJECT's config. `is_populated` only asks "is the
#     directory non-empty", so a leftover file is enough to route such a path into `repair`; there
#     `git -C <path> rev-parse --git-common-dir` walks UP and returns the superproject's gitdir, and
#     repair then pins `core.worktree` in the PARENT repo's per-worktree config — redirecting the
#     parent's main checkout at the submodule directory.
#
#     Measured on the live host 2026-08-06: the monorepo main checkout resolved to
#     `<monorepo>/.claude/worktrees/<slug>/platform`, `git status` reported 182 phantom deletions, and
#     the contract-mandated end-of-tick `branch-cleanup.sh` fail-closed on EVERY tick as a result.
#     The blast radius is the parent repository and every session sharing it, which is why this fails
#     closed rather than best-effort repairing.
c15="$tmp/c15"
mk_super "$c15"
git -C "$c15/super" submodule --quiet deinit -f sub >/dev/null
# The state that bit: not empty, but carrying no `.git` — so `is_populated` says yes and git escapes up.
echo leftover >"$c15/super/sub/leftover.txt"

report "parent-escape precondition: the submodule dir is non-empty" \
  "$([[ -n "$(ls -A "$c15/super/sub" 2>/dev/null)" ]] && echo yes || echo no)"
report "parent-escape precondition: it has no .git of its own" \
  "$([[ ! -e "$c15/super/sub/.git" ]] && echo yes || echo no)"
# PRECONDITION that makes the whole case meaningful: git really does resolve this path to the PARENT.
# If some future git stopped escaping upward, the assertions below would pass vacuously.
c15_escaped="$(cd "$c15/super/sub" && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
report "parent-escape precondition: git -C on it resolves to the SUPERPROJECT gitdir" \
  "$([[ "$c15_escaped" -ef "$c15/super/.git" ]] && echo yes || echo no)" "got=$c15_escaped"

out="$(cd "$c15/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?

# THE discriminating assertion — this is the production harm, and it is what goes RED without the fix.
c15_parent_key="$(git config -f "$c15/super/.git/config.worktree" core.worktree 2>/dev/null || true)"
report "parent-escape: never writes core.worktree into the SUPERPROJECT's per-worktree config" \
  "$([[ -z "$c15_parent_key" ]] && echo yes || echo no)" "parent core.worktree=${c15_parent_key:-<unset>}"

# The same harm stated as the user-visible symptom (#2694 AC-1): the parent still resolves to itself.
c15_top="$(git -C "$c15/super" rev-parse --show-toplevel 2>/dev/null || true)"
report "parent-escape: the superproject still resolves to its OWN root" \
  "$([[ -n "$c15_top" && "$c15_top" -ef "$c15/super" ]] && echo yes || echo no)" "toplevel=$c15_top"

report "parent-escape: the run FAILS rather than reporting success" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "parent-escape: it never reports 'isolated ✓'" \
  "$(grep -q 'isolated ✓' <<<"$out" && echo no || echo yes)" "$out"

# NEGATIVE CONTROL — the fix must refuse only the escaping case, not every repair. A genuinely
# initialised submodule must still be repaired and probed exactly as case 3 requires.
c15b="$tmp/c15b"
mk_super "$c15b"
out="$(cd "$c15b/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "parent-escape negative control: a properly initialised submodule still repairs (exit 0)" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "parent-escape negative control: its core.worktree is still pinned to the submodule's own path" \
  "$(has_submodule_pin "$c15b/super" && echo yes || echo no)"

# 15c. The second guard, and why it is not redundant with the `.git`-existence check: a `.git` that
#      EXISTS but points at the superproject passes that check while still resolving outward. Same
#      harm, different route — so it gets its own reproduction rather than riding on 12's.
c15c="$tmp/c15c"
mk_super "$c15c"
git -C "$c15c/super" submodule --quiet deinit -f sub >/dev/null
printf 'gitdir: %s\n' "$(real_dir "$c15c/super")/.git" >"$c15c/super/sub/.git"
report "outward-.git precondition: the .git entry exists (an existence check would NOT catch this)" \
  "$([[ -e "$c15c/super/sub/.git" ]] && echo yes || echo no)"
out="$(cd "$c15c/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
c15c_parent_key="$(git config -f "$c15c/super/.git/config.worktree" core.worktree 2>/dev/null || true)"
report "outward-.git: never writes core.worktree into the SUPERPROJECT's per-worktree config" \
  "$([[ -z "$c15c_parent_key" ]] && echo yes || echo no)" "parent core.worktree=${c15c_parent_key:-<unset>}"
report "outward-.git: the failure names the SUPERPROJECT gitdir" \
  "$(grep -q "SUPERPROJECT's gitdir" <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# 16. --advance must repair isolation BEFORE it runs any other `git -C <path>` command. A stale
#     shared `core.worktree` redirects that path at ANOTHER session's worktree, so every later
#     `git -C` reads that directory instead of the submodule.
#
#     MEASURED pre-fix behaviour (this is what the two discriminating assertions below catch, and
#     it is deliberately NOT the "writes into the other worktree" story): `status --porcelain` runs
#     first, sees the redirected-and-empty decoy against a HEAD that has files, calls that a dirty
#     working tree, and dies. So `--advance` fails with a misleading diagnosis on a checkout that
#     is not dirty at all, and — because it died before reaching the repair — leaves the stale
#     redirect in place for the next command to trip over. Repairing first makes the same run
#     succeed and clears the redirect.
c16="$tmp/c16"
mk_super "$c16"
(
  cd "$c16/remote-sub"
  echo next >file.txt
  git add file.txt
  git commit -q -m next
)
c16_new="$(git -C "$c16/remote-sub" rev-parse HEAD)"
(
  cd "$c16/super"
  git update-index --cacheinfo "160000,$c16_new,sub"
  git commit -q -m "bump sub"
)
# The victim: a directory standing in for another session's worktree.
c16_decoy="$c16/other-session-worktree"
mkdir -p "$c16_decoy"
# The hazard: a stale SHARED core.worktree pointing the submodule's gitdir at that directory.
git config -f "$c16/super/.git/modules/sub/config" core.worktree "$(real_dir "$c16_decoy")"
report "stale-redirect precondition: the shared core.worktree points at the other worktree" \
  "$([[ "$(git config -f "$c16/super/.git/modules/sub/config" core.worktree)" == "$(real_dir "$c16_decoy")" ]] &&
    echo yes || echo no)"
report "stale-redirect precondition: the other worktree is empty before --advance" \
  "$([[ -z "$(ls -A "$c16_decoy" 2>/dev/null)" ]] && echo yes || echo no)"

out="$(cd "$c16/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?

# DISCRIMINATING (both go RED when the repair is moved back after the checkout):
report "stale-redirect: the stale shared core.worktree is cleared" \
  "$([[ -z "$(git config -f "$c16/super/.git/modules/sub/config" core.worktree 2>/dev/null || true)" ]] &&
    echo yes || echo no)"
report "stale-redirect: --advance exits successfully" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "stale-redirect: --advance checks out the recorded pin" \
  "$([[ "$(git -C "$c16/super/sub" rev-parse HEAD 2>/dev/null)" == "$c16_new" ]] && echo yes || echo no)" "rc=$rc $out"

# SAFETY INVARIANT, not a discriminator: it holds pre-fix too, because the pre-fix run dies at the
# dirty-tree check before any checkout. Kept so a future reordering that DOES reach `checkout` with
# the redirect live cannot land silently.
report "stale-redirect: --advance never writes into the other session's worktree" \
  "$([[ -z "$(ls -A "$c16_decoy" 2>/dev/null)" ]] && echo yes || echo no)" \
  "decoy contains: $(find "$c16_decoy" -mindepth 1 -maxdepth 1 2>/dev/null | tr '\n' ' ')"

# 17. Hidden index flags make `status --porcelain` lie about cleanliness. Both forms must stop an
#     advance before checkout, even when the flagged file is unchanged between the two pins (the
#     exact case where checkout otherwise carries the hidden edit forward and exits successfully).
for flag in assume-unchanged skip-worktree; do
  c17="$tmp/c17-$flag"
  mk_super "$c17"
  c17_old="$(git -C "$c17/super/sub" rev-parse HEAD)"
  (
    cd "$c17/remote-sub"
    echo target >added.txt
    git add added.txt
    git commit -q -m "target pin"
  )
  c17_target="$(git -C "$c17/remote-sub" rev-parse HEAD)"
  (
    cd "$c17/super"
    git update-index --cacheinfo "160000,$c17_target,sub"
    git commit -q -m "bump sub"
  )
  git -C "$c17/super/sub" update-index "--$flag" file.txt
  echo "hidden edit" >>"$c17/super/sub/file.txt"
  report "advance hidden-$flag precondition: status is empty despite the edit" \
    "$([[ -z "$(git -C "$c17/super/sub" status --porcelain)" ]] && echo yes || echo no)"
  out="$(cd "$c17/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
  report "advance hidden-$flag: exits non-zero" \
    "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
  report "advance hidden-$flag: leaves the checkout at the old pin" \
    "$([[ "$(git -C "$c17/super/sub" rev-parse HEAD)" == "$c17_old" ]] && echo yes || echo no)"
  report "advance hidden-$flag: preserves the hidden edit" \
    "$(grep -q 'hidden edit' "$c17/super/sub/file.txt" && echo yes || echo no)"
done

# 18. A superproject replace ref must not substitute a different gitlink for the one recorded by
#     the actual HEAD commit. The helper must resolve HEAD:<path> with replacement objects disabled.
c18="$tmp/c18"
mk_super "$c18"
c18_parent="$(git -C "$c18/remote-sub" rev-parse HEAD)"
(
  cd "$c18/remote-sub"
  echo legitimate >legitimate.txt
  git add legitimate.txt
  git commit -q -m legitimate
)
c18_legitimate="$(git -C "$c18/remote-sub" rev-parse HEAD)"
(
  cd "$c18/remote-sub"
  git checkout -q --detach "$c18_parent"
  echo substituted >substituted.txt
  git add substituted.txt
  git commit -q -m substituted
  git checkout -q main
)
c18_substituted="$(git -C "$c18/remote-sub" rev-parse --verify "HEAD@{1}")"
(
  cd "$c18/super"
  git update-index --cacheinfo "160000,$c18_legitimate,sub"
  git commit -q -m "record legitimate pin"
  c18_actual_head="$(git rev-parse HEAD)"
  git update-index --cacheinfo "160000,$c18_substituted,sub"
  c18_replacement_tree="$(git write-tree)"
  c18_replacement_head="$(printf 'replacement head\n' |
    git commit-tree "$c18_replacement_tree" -p "$(git rev-parse "${c18_actual_head}^")")"
  git read-tree "$c18_actual_head"
  git replace "$c18_actual_head" "$c18_replacement_head"
)
report "advance super-replace precondition: ordinary HEAD:sub is substituted" \
  "$([[ "$(git -C "$c18/super" rev-parse HEAD:sub)" == "$c18_substituted" ]] && echo yes || echo no)"
report "advance super-replace precondition: no-replace HEAD:sub is legitimate" \
  "$([[ "$(git --no-replace-objects -C "$c18/super" rev-parse HEAD:sub)" == "$c18_legitimate" ]] &&
    echo yes || echo no)"
out="$(cd "$c18/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance super-replace: exits 0" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance super-replace: checks out the actual HEAD gitlink" \
  "$([[ "$(git -C "$c18/super/sub" rev-parse HEAD)" == "$c18_legitimate" ]] && echo yes || echo no)" \
  "actual=$(git -C "$c18/super/sub" rev-parse HEAD) expected=$c18_legitimate"

# 19. Replacement refs in the submodule must not change the tree materialised for the recorded SHA.
#     Git otherwise leaves HEAD naming the requested target while checking out substituted contents.
c19="$tmp/c19"
mk_super "$c19"
c19_parent="$(git -C "$c19/remote-sub" rev-parse HEAD)"
(
  cd "$c19/remote-sub"
  echo legitimate >file.txt
  git add file.txt
  git commit -q -m legitimate
)
c19_target="$(git -C "$c19/remote-sub" rev-parse HEAD)"
(
  cd "$c19/remote-sub"
  git checkout -q --detach "$c19_parent"
  echo substituted >file.txt
  git add file.txt
  git commit -q -m substituted
)
c19_substituted="$(git -C "$c19/remote-sub" rev-parse HEAD)"
git -C "$c19/super/sub" fetch -q origin "$c19_target"
git -C "$c19/super/sub" fetch -q origin "$c19_substituted"
git -C "$c19/super/sub" replace "$c19_target" "$c19_substituted"
(
  cd "$c19/super"
  git update-index --cacheinfo "160000,$c19_target,sub"
  git commit -q -m "record target pin"
)
report "advance submodule-replace precondition: ordinary target tree is substituted" \
  "$([[ "$(git -C "$c19/super/sub" show "$c19_target:file.txt")" == "substituted" ]] && echo yes || echo no)"
report "advance submodule-replace precondition: no-replace target tree is legitimate" \
  "$([[ "$(git --no-replace-objects -C "$c19/super/sub" show "$c19_target:file.txt")" == "legitimate" ]] &&
    echo yes || echo no)"
out="$(cd "$c19/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance submodule-replace: exits 0" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance submodule-replace: materialises the recorded commit's real tree" \
  "$([[ "$(cat "$c19/super/sub/file.txt")" == "legitimate" ]] && echo yes || echo no)" \
  "contents=$(cat "$c19/super/sub/file.txt")"

# 20. The old pin may ignore a path that the new pin starts tracking. Ordinary checkout overwrites
#     that local ignored file; --no-overwrite-ignore must instead abort and preserve it.
c20="$tmp/c20"
mk_super "$c20"
(
  cd "$c20/remote-sub"
  echo future.txt >.gitignore
  git add .gitignore
  git commit -q -m "ignore future path"
)
c20_old="$(git -C "$c20/remote-sub" rev-parse HEAD)"
git -C "$c20/super/sub" fetch -q origin "$c20_old"
git -C "$c20/super/sub" checkout -q --detach "$c20_old"
(
  cd "$c20/super"
  git update-index --cacheinfo "160000,$c20_old,sub"
  git commit -q -m "record ignore pin"
)
(
  cd "$c20/remote-sub"
  git rm -q .gitignore
  echo tracked-by-target >future.txt
  git add future.txt
  git commit -q -m "track future path"
)
c20_target="$(git -C "$c20/remote-sub" rev-parse HEAD)"
(
  cd "$c20/super"
  git update-index --cacheinfo "160000,$c20_target,sub"
  git commit -q -m "bump to tracked path"
)
echo precious-local-work >"$c20/super/sub/future.txt"
report "advance ignored-file precondition: status is empty" \
  "$([[ -z "$(git -C "$c20/super/sub" status --porcelain)" ]] && echo yes || echo no)"
out="$(cd "$c20/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance ignored-file: exits non-zero" "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance ignored-file: preserves ignored local work" \
  "$([[ "$(cat "$c20/super/sub/future.txt")" == "precious-local-work" ]] && echo yes || echo no)" \
  "contents=$(cat "$c20/super/sub/future.txt")"

# 21. A caller may have submodule.recurse=true in the populated submodule. The outer detach must
#     override that setting: --advance owns only the named checkout and must not mutate nested
#     submodules implicitly while moving it to the recorded pin.
c21="$tmp/c21"
mkdir -p "$c21"
git init -q "$c21/remote-nested"
(
  cd "$c21/remote-nested"
  echo old >nested.txt
  git add nested.txt
  git commit -q -m old
)
c21_nested_old="$(git -C "$c21/remote-nested" rev-parse HEAD)"
(
  cd "$c21/remote-nested"
  echo new >nested.txt
  git add nested.txt
  git commit -q -m new
)
c21_nested_new="$(git -C "$c21/remote-nested" rev-parse HEAD)"
git init -q "$c21/remote-sub"
(
  cd "$c21/remote-sub"
  echo outer >outer.txt
  git add outer.txt
  git commit -q -m init
  git submodule add -q ../remote-nested nested
  git -C nested checkout -q --detach "$c21_nested_old"
  git add .gitmodules nested
  git commit -q -m "record old nested pin"
)
c21_outer_old="$(git -C "$c21/remote-sub" rev-parse HEAD)"
(
  cd "$c21/remote-sub"
  git -C nested checkout -q --detach "$c21_nested_new"
  git add nested
  git commit -q -m "record new nested pin"
)
c21_outer_new="$(git -C "$c21/remote-sub" rev-parse HEAD)"
git init -q "$c21/super"
(
  cd "$c21/super"
  echo root >root.txt
  git add root.txt
  git commit -q -m init
  git submodule add -q ../remote-sub sub
  git -C sub checkout -q --detach "$c21_outer_old"
  git -C sub submodule update -q --init nested
  git add sub
  git commit -q -m "record old outer pin"
  git update-index --cacheinfo "160000,$c21_outer_new,sub"
  git commit -q -m "bump outer pin"
)
git -C "$c21/super/sub" config submodule.recurse true
report "advance no-recurse precondition: nested checkout is at the old pin" \
  "$([[ "$(git -C "$c21/super/sub/nested" rev-parse HEAD)" == "$c21_nested_old" ]] && echo yes || echo no)"
out="$(cd "$c21/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance no-recurse: fails closed on the stale nested checkout" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance no-recurse: names the nested mismatch" \
  "$(grep -q 'nested submodule checkout does not match' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
report "advance no-recurse: moves the named checkout to the recorded pin" \
  "$([[ "$(git -C "$c21/super/sub" rev-parse HEAD)" == "$c21_outer_new" ]] && echo yes || echo no)"
report "advance no-recurse: leaves the nested checkout untouched" \
  "$([[ "$(git -C "$c21/super/sub/nested" rev-parse HEAD)" == "$c21_nested_old" ]] && echo yes || echo no)" \
  "actual=$(git -C "$c21/super/sub/nested" rev-parse HEAD) expected=$c21_nested_old"
# A local ignore rule can hide that mismatch from the top-level status pre-check. Repeating
# --advance at the now-current outer pin must still run the explicit recursive validation.
git -C "$c21/super/sub" config submodule.nested.ignore all
report "advance already-at-pin precondition: status hides the stale nested checkout" \
  "$([[ -z "$(git -C "$c21/super/sub" status --porcelain --untracked-files=all)" ]] && echo yes || echo no)"
out="$(cd "$c21/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance already-at-pin: still fails closed on the stale nested checkout" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance already-at-pin: still names the nested mismatch" \
  "$(grep -q 'nested submodule checkout does not match' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# Matching the nested gitlink is not enough: ignore=all can hide tracked dirt from the outer status,
# and recursive submodule status reports only the matching commit marker.
git -C "$c21/super/sub/nested" checkout -q --detach "$c21_nested_new"
echo locally-modified >>"$c21/super/sub/nested/nested.txt"
report "advance nested-dirty precondition: parent status hides the tracked edit" \
  "$([[ -z "$(git -C "$c21/super/sub" status --porcelain --untracked-files=all)" ]] && echo yes || echo no)"
report "advance nested-dirty precondition: recursive status still reports a matching pin" \
  "$(sub_status="$(git -C "$c21/super/sub" submodule status --recursive)" && grep -q '^ ' <<<"$sub_status" &&
    echo yes || echo no)"
out="$(cd "$c21/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance nested-dirty: fails closed at the recorded outer pin" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance nested-dirty: names the residual checkout" \
  "$(grep -q 'residual files after advancing' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
git -C "$c21/super/sub/nested" restore nested.txt

# Hidden index flags suppress the same tracked edit even from the nested repository's own status.
# Validate both forms at every initialized level, not only in the named outer checkout.
for flag in assume-unchanged skip-worktree; do
  git -C "$c21/super/sub/nested" update-index "--$flag" nested.txt
  echo "hidden-$flag" >>"$c21/super/sub/nested/nested.txt"
  report "advance nested-hidden-$flag precondition: parent status is empty" \
    "$([[ -z "$(git -C "$c21/super/sub" status --porcelain --untracked-files=all --ignore-submodules=none)" ]] &&
      echo yes || echo no)"
  out="$(cd "$c21/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
  report "advance nested-hidden-$flag: fails closed at the recorded outer pin" \
    "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
  report "advance nested-hidden-$flag: names the hidden nested index flags" \
    "$(grep -q 'nested submodule has assume-unchanged/skip-worktree files' <<<"$out" && echo yes || echo no)" \
    "rc=$rc $out"
  report "advance nested-hidden-$flag: preserves the hidden edit" \
    "$(grep -q "hidden-$flag" "$c21/super/sub/nested/nested.txt" && echo yes || echo no)"
  git -C "$c21/super/sub/nested" update-index --no-assume-unchanged nested.txt
  git -C "$c21/super/sub/nested" update-index --no-skip-worktree nested.txt
  git -C "$c21/super/sub/nested" restore nested.txt
done

# A stale shared core.worktree can redirect the nested repository at another session while its HEAD
# still matches the gitlink. Parent status and recursive pin markers both remain clean under ignore=all.
c21_nested_gitdir="$(git -C "$c21/super/sub/nested" rev-parse --path-format=absolute --git-common-dir)"
c21_nested_decoy="$c21/nested-other-session"
mkdir -p "$c21_nested_decoy"
git config -f "$c21_nested_gitdir/config" core.worktree "$c21_nested_decoy"
c21_nested_top="$(git -C "$c21/super/sub/nested" rev-parse --show-toplevel)"
report "advance nested-isolation precondition: nested checkout resolves to the decoy" \
  "$([[ "$c21_nested_top" -ef "$c21_nested_decoy" ]] && echo yes || echo no)" \
  "got=$c21_nested_top configured=$(git config -f "$c21_nested_gitdir/config" core.worktree 2>/dev/null || true)"
report "advance nested-isolation precondition: parent status stays empty" \
  "$([[ -z "$(git -C "$c21/super/sub" status --porcelain --untracked-files=all)" ]] && echo yes || echo no)"
out="$(cd "$c21/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance nested-isolation: fails closed at the recorded outer pin" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance nested-isolation: names the nested isolation failure" \
  "$(grep -q 'nested submodule isolation' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
git config -f "$c21_nested_gitdir/config" --unset-all core.worktree

# 22. Removing an initialized nested submodule makes recursive status vacuous because the target no
#     longer declares that gitlink. The old nested repository remains as residue, and a target-side
#     ignore rule hides it from both status and a single-force clean dry run. The stronger embedded-
#     repository probe must detect it on the transition and on an already-at-pin retry.
git -C "$c21/super/sub/nested" checkout -q --detach "$c21_nested_new"
git -C "$c21/super/sub" config --unset submodule.nested.ignore
(
  cd "$c21/remote-sub"
  git rm -qf nested
  printf 'nested/\n' >.gitignore
  git add .gitignore .gitmodules
  git commit -q -m "remove nested submodule"
)
c22_outer_removed="$(git -C "$c21/remote-sub" rev-parse HEAD)"
(
  cd "$c21/super"
  git update-index --cacheinfo "160000,$c22_outer_removed,sub"
  git commit -q -m "record outer pin without nested"
)
report "advance removed-nested precondition: named checkout is clean" \
  "$([[ -z "$(git -C "$c21/super/sub" status --porcelain --untracked-files=all)" ]] && echo yes || echo no)"
out="$(cd "$c21/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance removed-nested: fails closed on residual files" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance removed-nested: names the residual checkout" \
  "$(grep -q 'embedded repository residue after advancing' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
report "advance removed-nested: moves the named checkout to the recorded pin" \
  "$([[ "$(git -C "$c21/super/sub" rev-parse HEAD)" == "$c22_outer_removed" ]] && echo yes || echo no)"
report "advance removed-nested: preserves the old nested repository for explicit handling" \
  "$([[ -e "$c21/super/sub/nested/.git" ]] && echo yes || echo no)"
report "advance removed-nested retry precondition: ignored residue is hidden from status" \
  "$([[ -z "$(git -C "$c21/super/sub" status --porcelain --untracked-files=all --ignore-submodules=none)" ]] &&
    echo yes || echo no)"
out="$(cd "$c21/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "advance removed-nested retry: still fails closed at the recorded pin" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "advance removed-nested retry: still names the residual checkout" \
  "$(grep -q 'embedded repository residue after advancing' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# --- --sync (monorepo#2833): after the superproject moves from <from> to a PR head, every changed
# gitlink must end on HEAD's pin. Detaching moves only the superproject; these cases prove the
# submodule half: a changed pin is advanced, an added submodule is populated, a removed one that
# left content behind is refused, and every failure is loud.
c40="$tmp/c40"
mk_super "$c40"
c40_from="$(git -C "$c40/super" rev-parse HEAD)"
(
  cd "$c40/remote-sub"
  echo next >file.txt
  git add file.txt
  git commit -q -m next
)
c40_new="$(git -C "$c40/remote-sub" rev-parse HEAD)"
(
  cd "$c40/super"
  git update-index --cacheinfo "160000,$c40_new,sub"
  git commit -q -m "bump sub"
)
report "sync fixture: the superproject is on the bump while sub is still on the old pin" \
  "$([[ "$(git -C "$c40/super" submodule status -- sub)" == +* ]] && echo yes || echo no)"
out="$(cd "$c40/super" && "$helper" --sync HEAD 2>&1)" && rc=0 || rc=$?
report "sync: no change since <from> is a no-op that exits 0" \
  "$([[ $rc -eq 0 ]] && grep -q 'in sync with HEAD' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
echo dirt >"$c40/super/sub/dirt.txt"
out="$(cd "$c40/super" && "$helper" --sync "$c40_from" 2>&1)" && rc=0 || rc=$?
report "sync: a dirty checkout on a changed pin fails closed" \
  "$([[ $rc -ne 0 ]] && grep -q 'dirty working tree' <<<"$out" && ! grep -q 'in sync with HEAD' <<<"$out" &&
    echo yes || echo no)" "rc=$rc $out"
rm "$c40/super/sub/dirt.txt"
out="$(cd "$c40/super" && "$helper" --sync "$c40_from" 2>&1)" && rc=0 || rc=$?
report "sync: a changed pin is advanced and the run exits 0" \
  "$([[ $rc -eq 0 ]] && [[ "$(git -C "$c40/super/sub" rev-parse HEAD)" == "$c40_new" ]] && echo yes || echo no)" \
  "rc=$rc $out"
report "sync: the changed path reads as in sync afterwards" \
  "$([[ "$(git -C "$c40/super" submodule status -- sub)" == ' '* ]] && echo yes || echo no)"
out="$(cd "$c40/super" && "$helper" --sync not-a-commit 2>&1)" && rc=0 || rc=$?
report "sync: an unknown <from> fails closed" \
  "$([[ $rc -ne 0 ]] && grep -q 'is not a commit' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# Added and removed submodules, driven from a linked superproject worktree (the agent execution
# model), where a detach onto a commit that introduces a submodule leaves an empty directory.
c41="$tmp/c41"
mk_super "$c41"
git init -q "$c41/remote-sub2"
(
  cd "$c41/remote-sub2"
  echo two >two.txt
  git add two.txt
  git commit -q -m init
)
c41_from="$(git -C "$c41/super" rev-parse HEAD)"
git config --file "$GIT_CONFIG_GLOBAL" "url.$c41/remote-sub2.insteadOf" https://github.com/devantler-tech/remote-sub2
(
  cd "$c41/super"
  git submodule add -q https://github.com/devantler-tech/remote-sub2 sub2
  git commit -q -m "add sub2"
)
c41_target="$(git -C "$c41/super" rev-parse HEAD)"
git -C "$c41/super" worktree add -q --detach "$c41/wt" "$c41_from"
git -C "$c41/wt" checkout -q --detach "$c41_target"
report "sync add fixture: the detach leaves the new submodule empty" \
  "$([[ -d "$c41/wt/sub2" && -z "$(ls -A "$c41/wt/sub2")" ]] && echo yes || echo no)"
# A configured update command must not run: --sync initialises with --checkout.
git -C "$c41/wt" config submodule.sub2.update "!touch $c41/update-command-ran"
out="$(cd "$c41/wt" && "$helper" --sync "$c41_from" 2>&1)" && rc=0 || rc=$?
report "sync: an added submodule is populated at HEAD's pin" \
  "$([[ $rc -eq 0 && -f "$c41/wt/sub2/two.txt" ]] &&
    [[ "$(git -C "$c41/wt/sub2" rev-parse HEAD)" == "$(git -C "$c41/wt" rev-parse HEAD:sub2)" ]] &&
    echo yes || echo no)" "rc=$rc $out"
report "sync: the added submodule is isolated in the linked worktree" \
  "$(grep -q 'sub2 — isolated' <<<"$out" && echo yes || echo no)" "$out"
report "sync: an unchanged uninitialised submodule is left alone" \
  "$([[ -z "$(ls -A "$c41/wt/sub" 2>/dev/null)" ]] && echo yes || echo no)"
git -C "$c41/wt" checkout -q --detach "$c41_from" 2>/dev/null || true
report "sync remove fixture: the old submodule's content is left behind" \
  "$([[ -f "$c41/wt/sub2/two.txt" ]] && echo yes || echo no)"
out="$(cd "$c41/wt" && "$helper" --sync "$c41_target" 2>&1)" && rc=0 || rc=$?
report "sync: a removed submodule that left content behind fails closed" \
  "$([[ $rc -ne 0 ]] && grep -q "'sub2' is no longer a submodule at HEAD" <<<"$out" && echo yes || echo no)" \
  "rc=$rc $out"

# A submodule re-added at a newer pin, while this worktree still holds the old checkout, is moved
# with --advance: init mode would only repair it and leave it on the old commit.
c42="$tmp/c42"
mk_super "$c42"
(
  cd "$c42/super"
  git rm -q --cached sub
  git commit -q -m "stop tracking sub"
)
c42_from="$(git -C "$c42/super" rev-parse HEAD)"
(
  cd "$c42/remote-sub"
  echo newer >file.txt
  git add file.txt
  git commit -q -m newer
)
c42_new="$(git -C "$c42/remote-sub" rev-parse HEAD)"
(
  cd "$c42/super"
  git update-index --add --cacheinfo "160000,$c42_new,sub"
  git commit -q -m "re-add sub at a newer pin"
)
out="$(cd "$c42/super" && "$helper" --sync "$c42_from" 2>&1)" && rc=0 || rc=$?
report "sync: a re-added submodule still checked out here is advanced to the new pin" \
  "$([[ $rc -eq 0 ]] && [[ "$(git -C "$c42/super/sub" rev-parse HEAD)" == "$c42_new" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# A gitlink replaced by a tracked directory leaves HEAD's own files there, which is not residue.
c43="$tmp/c43"
mk_super "$c43"
c43_from="$(git -C "$c43/super" rev-parse HEAD)"
(
  cd "$c43/super"
  git rm -q sub
  mkdir sub
  echo tracked >sub/plain.txt
  git add sub/plain.txt
  git commit -q -m "replace the submodule with a tracked directory"
)
out="$(cd "$c43/super" && "$helper" --sync "$c43_from" 2>&1)" && rc=0 || rc=$?
report "sync: a gitlink replaced by a tracked directory is not refused as residue" \
  "$([[ $rc -eq 0 ]] && grep -q 'sub — removed at HEAD' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# A removed submodule's directory that cannot be listed is unexamined, so the run must fail.
c44="$tmp/c44"
mk_super "$c44"
c44_from="$(git -C "$c44/super" rev-parse HEAD)"
(
  cd "$c44/super"
  git rm -q sub
  git commit -q -m "remove sub"
)
mkdir -p "$c44/super/sub/leftover"
chmod 000 "$c44/super/sub"
out="$(cd "$c44/super" && "$helper" --sync "$c44_from" 2>&1)" && rc=0 || rc=$?
chmod 755 "$c44/super/sub"
if ls -A "$c44/super/sub" >/dev/null 2>&1 && [ "$(id -u)" -ne 0 ]; then
  report "sync: an unreadable removed-submodule directory fails closed" \
    "$([[ $rc -ne 0 ]] && grep -q "cannot inspect 'sub'" <<<"$out" && echo yes || echo no)" "rc=$rc $out"
fi

# Round 3 of review on #3625.
report "sync: a configured submodule update command does not run" \
  "$([[ ! -e "$c41/update-command-ran" ]] && echo yes || echo no)"

# Anything HEAD does not track beside a tracked directory that replaced the gitlink is residue.
echo leftover >"$c43/super/sub/leftover.txt"
out="$(cd "$c43/super" && "$helper" --sync "$c43_from" 2>&1)" && rc=0 || rc=$?
report "sync: an untracked leftover beside a replacing tracked directory fails closed" \
  "$([[ $rc -ne 0 ]] && grep -q "content HEAD does not track" <<<"$out" && echo yes || echo no)" "rc=$rc $out"
rm -f "$c43/super/sub/leftover.txt"

# A path git would quote in plain raw output (here non-ASCII) is checked at its real location.
c48="$tmp/c48"
mk_super "$c48"
(
  cd "$c48/super"
  git submodule add -q ../remote-sub "mód"
  git commit -q -m "add a non-ASCII submodule path"
)
c48_from="$(git -C "$c48/super" rev-parse HEAD)"
(
  cd "$c48/super"
  git rm -q --cached "mód"
  git config -f .gitmodules --remove-section "submodule.mód"
  git add .gitmodules
  git commit -q -m "remove it but leave the checkout"
)
out="$(cd "$c48/super" && "$helper" --sync "$c48_from" 2>&1)" && rc=0 || rc=$?
report "sync: a removed non-ASCII submodule that left its repository behind fails closed" \
  "$([[ $rc -ne 0 ]] && grep -q "still holds its old repository" <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# A PR can register any URL. An added submodule outside devantler-tech is refused before anything
# contacts it. The URL uses the reserved `.invalid` domain, so even a regression cannot reach a real
# host.
c49="$tmp/c49"
mk_super "$c49"
c49_from="$(git -C "$c49/super" rev-parse HEAD)"
(
  cd "$c49/super"
  git config -f .gitmodules submodule.outside.path outside
  git config -f .gitmodules submodule.outside.url https://example.invalid/someone-else/outside
  git update-index --add --cacheinfo "160000,$(git -C "$c49/remote-sub" rev-parse HEAD),outside"
  git add .gitmodules
  git commit -q -m "add a submodule outside the portfolio"
)
out="$(cd "$c49/super" && "$helper" --sync "$c49_from" 2>&1)" && rc=0 || rc=$?
report "sync: an added submodule outside devantler-tech is refused before cloning" \
  "$([[ $rc -ne 0 ]] && grep -q "outside devantler-tech" <<<"$out" &&
    [[ -z "$(ls -A "$c49/super/outside" 2>/dev/null)" ]] && echo yes || echo no)" "rc=$rc $out"

# Round 4 of review on #3625.
# An added submodule whose path contains a space is compared whole and populated.
c54="$tmp/c54"
mk_super "$c54"
c54_from="$(git -C "$c54/super" rev-parse HEAD)"
git config --file "$GIT_CONFIG_GLOBAL" "url.$c54/remote-sub.insteadOf" https://github.com/devantler-tech/remote-sub-c54
(
  cd "$c54/super"
  git config -f .gitmodules "submodule.with space.path" "with space"
  git config -f .gitmodules "submodule.with space.url" https://github.com/devantler-tech/remote-sub-c54
  git update-index --add --cacheinfo "160000,$(git -C "$c54/remote-sub" rev-parse HEAD),with space"
  git add .gitmodules
  git commit -q -m "add a submodule whose path has a space"
)
mkdir -p "$c54/super/with space"
out="$(cd "$c54/super" && "$helper" --sync "$c54_from" 2>&1)" && rc=0 || rc=$?
report "sync: an added submodule path containing a space is populated" \
  "$([[ $rc -eq 0 && -f "$c54/super/with space/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# `submodule update --init` clones a URL already recorded in the superproject's config, so a stale
# recorded URL outside the portfolio is refused even when .gitmodules names a portfolio repository.
c55="$tmp/c55"
mk_super "$c55"
c55_from="$(git -C "$c55/super" rev-parse HEAD)"
(
  cd "$c55/super"
  git config -f .gitmodules submodule.extra.path extra
  git config -f .gitmodules submodule.extra.url https://github.com/devantler-tech/remote-sub-c55
  git update-index --add --cacheinfo "160000,$(git -C "$c55/remote-sub" rev-parse HEAD),extra"
  git add .gitmodules
  git commit -q -m "add a portfolio submodule"
  git config submodule.extra.url https://example.invalid/someone-else/stale
)
out="$(cd "$c55/super" && "$helper" --sync "$c55_from" 2>&1)" && rc=0 || rc=$?
report "sync: a stale recorded submodule URL outside devantler-tech is refused" \
  "$([[ $rc -ne 0 ]] && grep -q "outside devantler-tech" <<<"$out" &&
    [[ -z "$(ls -A "$c55/super/extra" 2>/dev/null)" ]] && echo yes || echo no)" "rc=$rc $out"

# A removed submodule's directory that can be listed but not searched hides its `.git`.
c56="$tmp/c56"
mk_super "$c56"
c56_from="$(git -C "$c56/super" rev-parse HEAD)"
(
  cd "$c56/super"
  git rm -q --cached sub
  git config -f .gitmodules --remove-section submodule.sub
  git add .gitmodules
  git commit -q -m "remove sub but leave the checkout"
)
chmod 444 "$c56/super/sub"
out="$(cd "$c56/super" && "$helper" --sync "$c56_from" 2>&1)" && rc=0 || rc=$?
chmod 755 "$c56/super/sub"
if [ "$(id -u)" -ne 0 ]; then
  report "sync: a listable but unsearchable removed-submodule directory fails closed" \
    "$([[ $rc -ne 0 ]] && grep -q "cannot inspect 'sub'" <<<"$out" && echo yes || echo no)" "rc=$rc $out"
fi

# --- Origin identity (monorepo#2941): a checkout that resolves to itself can still be the wrong
# repository. The submodule must have, as its origin, the repository .gitmodules registers.
c30="$tmp/c30"
mk_super "$c30"
git init -q "$c30/other-repo"
out="$(cd "$c30/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity control: the matching origin passes --check" \
  "$([[ $rc -eq 0 ]] && grep -q 'sub — isolated' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
git -C "$c30/super/sub" remote set-url origin "$c30/other-repo"
out="$(cd "$c30/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity: a foreign origin fails --check" \
  "$([[ $rc -ne 0 ]] && echo yes || echo no)" "rc=$rc $out"
report "origin identity: names the wrong repository" \
  "$(grep -q 'sub — WRONG REPOSITORY' <<<"$out" && echo yes || echo no)" "$out"
report "origin identity: never prints isolated for it" \
  "$(grep -q 'sub — isolated' <<<"$out" && echo no || echo yes)" "$out"
out="$(cd "$c30/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "origin identity: init mode also refuses a foreign origin" \
  "$([[ $rc -ne 0 ]] && grep -q 'WRONG REPOSITORY' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
git -C "$c30/super/sub" remote remove origin
out="$(cd "$c30/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity: a missing origin fails closed" \
  "$([[ $rc -ne 0 ]] && grep -q 'cannot verify which repository' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

norm() {
  # shellcheck source=/dev/null
  . "$helper" >/dev/null 2>&1
  normalize_url "$1"
}
c_norm_ssh="$(norm git@github.com:devantler-tech/World-At-Ruin.git)"
c_norm_https="$(norm https://github.com/devantler-tech/world-at-ruin)"
report "normalize_url: SSH and HTTPS spellings of one repository compare equal" \
  "$([[ "$c_norm_ssh" == "$c_norm_https" ]] && echo yes || echo no)" \
  "$c_norm_ssh vs $c_norm_https"
report "normalize_url: ssh:// and credentialed https:// reduce to host/owner/repo" \
  "$([[ "$(norm ssh://git@github.com/devantler-tech/ksail.git)" == "github.com/devantler-tech/ksail" &&
  "$(norm https://x@github.com/devantler-tech/ksail/)" == "github.com/devantler-tech/ksail" ]] &&
    echo yes || echo no)"
c_norm_mono="$(norm git@github.com:devantler-tech/monorepo.git)"
c_norm_plugins="$(norm git@github.com:devantler-tech/agent-plugins.git)"
report "normalize_url: a different repository stays different" \
  "$([[ "$c_norm_mono" != "$c_norm_plugins" ]] && echo yes || echo no)"
report "normalize_url: cleartext http:// never equals the https:// or SSH spelling" \
  "$([[ "$(norm http://github.com/devantler-tech/ksail)" != "$(norm https://github.com/devantler-tech/ksail)" &&
  "$(norm git://github.com/devantler-tech/ksail)" != "$(norm git@github.com:devantler-tech/ksail.git)" ]] &&
    echo yes || echo no)"
report "normalize_url: a non-GitHub host keeps its path case, and folds its host" \
  "$([[ "$(norm https://Git.Example.com/Org/Repo)" == "https://git.example.com/Org/Repo" ]] && echo yes || echo no)" \
  "$(norm https://Git.Example.com/Org/Repo)"

# Origin identity is checked BEFORE repair: a foreign checkout is refused untouched. Control: the
# matching checkout is repaired (repair pins core.worktree into config.worktree).
c31="$tmp/c31"
mk_super "$c31"
out="$(cd "$c31/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "origin before repair control: the matching checkout is repaired" \
  "$([[ $rc -eq 0 ]] &&
    [[ -n "$(git config -f "$c31/super/.git/modules/sub/config.worktree" core.worktree 2>/dev/null || true)" ]] &&
    echo yes || echo no)" "rc=$rc $out"
c32="$tmp/c32"
mk_super "$c32"
git init -q "$c32/other-repo"
git -C "$c32/super/sub" remote set-url origin "$c32/other-repo"
out="$(cd "$c32/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "origin before repair: a foreign checkout is refused" \
  "$([[ $rc -ne 0 ]] && grep -q 'refusing to repair it' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
report "origin before repair: the foreign checkout's config is left untouched" \
  "$([[ ! -e "$c32/super/.git/modules/sub/config.worktree" ]] && echo yes || echo no)"

# The expectation for a relative registration comes from .gitmodules, never from the mutable
# recorded submodule.<name>.url: pointing both that value and the origin at a foreign repository
# must still fail.
c33="$tmp/c33"
mk_super "$c33"
git init -q "$c33/other-repo"
git -C "$c33/super" config submodule.sub.url "$c33/other-repo"
git -C "$c33/super/sub" remote set-url origin "$c33/other-repo"
out="$(cd "$c33/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "relative registration: a rewritten submodule.<name>.url cannot vouch for a foreign origin" \
  "$([[ $rc -ne 0 ]] && grep -q 'sub — WRONG REPOSITORY' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

report "normalize_url: only https, ssh and scp-like spellings drop their scheme (file://, ftp:// stay distinct)" \
  "$([[ "$(norm file://github.com/devantler-tech/ksail)" != "$(norm https://github.com/devantler-tech/ksail)" &&
  "$(norm ftp://github.com/devantler-tech/ksail)" != "$(norm https://github.com/devantler-tech/ksail)" &&
  "$(norm SSH://git@github.com/devantler-tech/ksail)" == "$(norm https://github.com/devantler-tech/ksail)" ]] &&
    echo yes || echo no)"

# Several origin URLs are ambiguous: git fetches from the first, `config --get` reads the last, so
# a matching last value could hide a foreign first one.
c36="$tmp/c36"
mk_super "$c36"
c36_own="$(git -C "$c36/super/sub" config --get remote.origin.url)"
git init -q "$c36/other-repo"
git -C "$c36/super/sub" config --replace-all remote.origin.url "$c36/other-repo"
git -C "$c36/super/sub" config --add remote.origin.url "$c36_own"
out="$(cd "$c36/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity: several origin URLs fail closed even when the last one matches" \
  "$([[ $rc -ne 0 ]] && grep -q 'sub — cannot verify which repository' <<<"$out" &&
    echo yes || echo no)" "rc=$rc $out"

# The origin is checked BEFORE the probe worktree is created, so a rejected repository's hooks never
# run. Control first: with the right origin, the probe's checkout does run post-checkout.
c37="$tmp/c37"
mk_super "$c37"
c37_hook="$(git -C "$c37/super/sub" rev-parse --path-format=absolute --git-common-dir)/hooks/post-checkout"
printf '#!/bin/sh\ntouch "%s"\n' "$c37/hook-ran" >"$c37_hook"
chmod +x "$c37_hook"
out="$(cd "$c37/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin before probe control: the probe's checkout runs the submodule's post-checkout hook" \
  "$([[ $rc -eq 0 && -e "$c37/hook-ran" ]] && echo yes || echo no)" "rc=$rc $out"
rm -f "$c37/hook-ran"
git init -q "$c37/other-repo"
git -C "$c37/super/sub" remote set-url origin "$c37/other-repo"
out="$(cd "$c37/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin before probe: a foreign checkout is rejected without running its hooks" \
  "$([[ $rc -ne 0 && ! -e "$c37/hook-ran" ]] && grep -q 'sub — WRONG REPOSITORY' <<<"$out" && echo yes || echo no)" \
  "rc=$rc $out"

# A nested checkout is checked against the .gitmodules of the parent that declares it.
c38="$tmp/c38"
mkdir -p "$c38"
git init -q "$c38/remote-nested"
(
  cd "$c38/remote-nested"
  echo n >n.txt
  git add n.txt
  git commit -q -m init
)
git init -q "$c38/remote-sub"
(
  cd "$c38/remote-sub"
  echo outer >outer.txt
  git add outer.txt
  git commit -q -m init
  git submodule add -q ../remote-nested nested
  git commit -q -m "add nested"
)
git init -q "$c38/super"
(
  cd "$c38/super"
  echo root >root.txt
  git add root.txt
  git commit -q -m init
  git submodule add -q ../remote-sub sub
  git -C sub submodule update -q --init nested
  git commit -q -m "add sub"
)
out="$(cd "$c38/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "nested origin control: a nested checkout of the declared repository passes --advance" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
git init -q "$c38/other-repo"
git -C "$c38/super/sub/nested" remote set-url origin "$c38/other-repo"
out="$(cd "$c38/super" && "$helper" --advance sub 2>&1)" && rc=0 || rc=$?
report "nested origin: a nested checkout of a foreign repository fails --advance" \
  "$([[ $rc -ne 0 ]] && grep -q 'sub/nested — WRONG REPOSITORY' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# Round 3 of review on #3624: a sparse fresh checkout, an insteadOf rewrite, a doubly-registered
# path, and a credential in a mismatching origin URL.
c11c="$tmp/c11c"
mk_super "$c11c"
git -C "$c11c/super" submodule --quiet deinit -f sub >/dev/null
sparse_shim="$tmp/shim-sparse"
mkdir -p "$sparse_shim"
cat >"$sparse_shim/git" <<SHIM
#!/usr/bin/env bash
# Run 'submodule update' for real, then hide the pinned file behind skip-worktree and delete it.
for a in "\$@"; do [[ "\$a" == "submodule" ]] && seen_sub=1; [[ "\$a" == "update" ]] && seen_upd=1; done
"$real_git" "\$@" || exit \$?
if [[ -n "\${seen_sub:-}" && -n "\${seen_upd:-}" ]]; then
  "$real_git" -C sub update-index --skip-worktree file.txt && rm -f sub/file.txt
fi
SHIM
chmod +x "$sparse_shim/git"
out="$(cd "$c11c/super" && PATH="$sparse_shim:$PATH" "$helper" sub 2>&1)" && rc=0 || rc=$?
report "sparse init precondition: status hides the missing pinned file" \
  "$([[ ! -e "$c11c/super/sub/file.txt" &&
    -z "$(git -C "$c11c/super/sub" status --porcelain --untracked-files=no)" ]] && echo yes || echo no)"
report "sparse init: a fresh checkout with skip-worktree files fails and never reports isolated" \
  "$([[ $rc -ne 0 ]] && grep -q 'hidden by skip-worktree' <<<"$out" && ! grep -q 'isolated ✓' <<<"$out" &&
    echo yes || echo no)" "rc=$rc $out"

c45="$tmp/c45"
mk_super "$c45"
c45_own="$(git -C "$c45/super/sub" config --get remote.origin.url)"
git init -q "$c45/other-repo"
git -C "$c45/super/sub" config "url.$c45/other-repo.insteadOf" "$c45_own"
out="$(cd "$c45/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity: an insteadOf rewrite to a foreign repository fails --check" \
  "$([[ $rc -ne 0 ]] && grep -q 'sub — WRONG REPOSITORY' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

c46="$tmp/c46"
mk_super "$c46"
git -C "$c46/super" config -f .gitmodules submodule.dup.path sub
git -C "$c46/super" config -f .gitmodules submodule.dup.url ../elsewhere
out="$(cd "$c46/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity: a path registered twice in .gitmodules fails closed" \
  "$([[ $rc -ne 0 ]] && grep -q 'registers this path more than once' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

c47="$tmp/c47"
mk_super "$c47"
git -C "$c47/super/sub" remote set-url origin "https://someone:not-a-real-token@example.invalid/org/repo"
out="$(cd "$c47/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity: a mismatching credentialed origin is reported without its credential" \
  "$([[ $rc -ne 0 ]] && grep -q 'sub — WRONG REPOSITORY' <<<"$out" && ! grep -q 'not-a-real-token' <<<"$out" &&
    grep -q 'https://example.invalid/org/repo' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# Round 4 of review on #3624.
report "normalize_url: a non-GitHub host keeps its transport (HTTPS and SSH stay distinct)" \
  "$([[ "$(norm https://git.example.com/org/repo)" != "$(norm git@git.example.com:org/repo)" ]] && echo yes || echo no)"
report "normalize_url: a local path keeps its .git suffix" \
  "$([[ "$(norm "$tmp/absent/product.git")" != "$(norm "$tmp/absent/product")" ]] && echo yes || echo no)"
c52="$tmp/c52"
mk_super "$c52"
git -C "$c52/super/sub" remote set-url origin "https://example.invalid/org/repo?access_token=not-a-real-secret#frag"
out="$(cd "$c52/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity: a query or fragment in a mismatching origin is not printed" \
  "$([[ $rc -ne 0 ]] && grep -q 'sub — WRONG REPOSITORY' <<<"$out" && ! grep -q 'not-a-real-secret' <<<"$out" &&
    echo yes || echo no)" "rc=$rc $out"

# A relative registration resolves against the branch's tracking remote, as git resolves it, not
# against `origin` when the branch tracks something else.
c53="$tmp/c53"
mk_super "$c53"
git -C "$c53/super" remote add upstream "$c53/up/super"
git -C "$c53/super" remote add origin "$c53/fork/super"
git -C "$c53/super" config branch.main.remote upstream
git -C "$c53/super/sub" remote set-url origin "$c53/fork/remote-sub"
out="$(cd "$c53/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity: a relative URL resolves against the tracking remote, not origin" \
  "$([[ $rc -ne 0 ]] && grep -q 'sub — WRONG REPOSITORY' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
git -C "$c53/super/sub" remote set-url origin "$c53/up/remote-sub"
out="$(cd "$c53/super" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "origin identity control: the tracking remote's sibling passes" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"

# Round 5 of review on #3625.
# 1. Check ancestors before declaring removed paths clean
c57="$tmp/c57"
mk_super "$c57"
(
  cd "$c57/super"
  mkdir -p parent
  git config -f .gitmodules submodule.nested.path parent/sub
  git config -f .gitmodules submodule.nested.url ../remote-sub
  git update-index --add --cacheinfo "160000,$(git -C "$c57/remote-sub" rev-parse HEAD),parent/sub"
  git add .gitmodules
  git commit -q -m "add parent/sub"
)
c57_from="$(git -C "$c57/super" rev-parse HEAD)"
(
  cd "$c57/super"
  git rm -q --cached parent/sub
  git config -f .gitmodules --remove-section submodule.nested
  git add .gitmodules
  git commit -q -m "remove parent/sub"
)
chmod 000 "$c57/super/parent"
out="$(cd "$c57/super" && "$helper" --sync "$c57_from" 2>&1)" && rc=0 || rc=$?
chmod 755 "$c57/super/parent"
if [ "$(id -u)" -ne 0 ]; then
  report "sync: an unsearchable ancestor of a removed path fails closed" \
    "$([[ $rc -ne 0 ]] && grep -q "cannot inspect 'parent/sub'" <<<"$out" && echo yes || echo no)" "rc=$rc $out"
fi

# 2. Validate the populated checkout's remote before advancing
c58="$tmp/c58"
mk_super "$c58"
c58_from="$(git -C "$c58/super" rev-parse HEAD)"
(
  cd "$c58/remote-sub"
  echo v2 >file.txt
  git commit -q -a -m v2
)
c58_new="$(git -C "$c58/remote-sub" rev-parse HEAD)"
(
  cd "$c58/super"
  git update-index --cacheinfo "160000,$c58_new,sub"
  git commit -q -m "bump sub"
)
git -C "$c58/super/sub" remote set-url origin "https://example.invalid/outside/repo"
out="$(cd "$c58/super" && "$helper" --sync "$c58_from" 2>&1)" && rc=0 || rc=$?
report "sync: a populated submodule with foreign origin remote is refused before advance" \
  "$([[ $rc -ne 0 ]] && grep -q "WRONG REPOSITORY" <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# 3. Dangling .git entries as removal residue
c60="$tmp/c60"
mk_super "$c60"
c60_from="$(git -C "$c60/super" rev-parse HEAD)"
(
  cd "$c60/super"
  git rm -q sub
  git commit -q -m "remove sub"
)
mkdir -p "$c60/super/sub"
ln -s "$tmp/absent-target" "$c60/super/sub/.git"
out="$(cd "$c60/super" && "$helper" --sync "$c60_from" 2>&1)" && rc=0 || rc=$?
report "sync: a dangling .git symlink in a removed path fails closed" \
  "$([[ $rc -ne 0 ]] && grep -q "still holds its old repository" <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# 4. Nested submodule removal with accessible ancestor terminates and syncs
c61="$tmp/c61"
mk_super "$c61"
mkdir -p "$c61/super/parent"
(
  cd "$c61/super"
  git submodule add -q ../remote-sub parent/sub
  git commit -q -m "add parent/sub"
)
c61_from="$(git -C "$c61/super" rev-parse HEAD)"
(
  cd "$c61/super"
  git rm -q parent/sub
  git config -f .gitmodules --remove-section submodule.parent/sub 2>/dev/null || true
  git add .gitmodules
  git commit -q -m "remove parent/sub"
  rm -rf parent
)
out="$(cd "$c61/super" && "$helper" --sync "$c61_from" 2>&1)" && rc=0 || rc=$?
report "sync: a clean nested removal terminates and reports nothing left behind" \
  "$([[ $rc -eq 0 ]] && grep -q "nothing left behind" <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# 5. Retained submodule repository with foreign remote under .git/modules fails closed
c62="$tmp/c62"
mk_super "$c62"
c62_from="$(git -C "$c62/super" rev-parse HEAD)"
(
  cd "$c62/super"
  # Add a portfolio-registered submodule
  git config -f .gitmodules "submodule.retained.path" "retained"
  git config -f .gitmodules "submodule.retained.url" "https://github.com/devantler-tech/allowed-repo"
  # Add commit tree entry for gitlink
  git update-index --add --cacheinfo "160000,$(git -C "$c62/remote-sub" rev-parse HEAD),retained"
  git add .gitmodules
  git commit -q -m "add retained"
  # Simulate retained module repository in .git/modules/retained with foreign remote
  mkdir -p .git/modules/retained
  git init -q --bare .git/modules/retained
  git -C .git/modules/retained remote add origin "https://example.invalid/outside/repo"
)
out="$(cd "$c62/super" && "$helper" --sync "$c62_from" 2>&1)" && rc=0 || rc=$?
report "sync: a retained submodule repository with foreign origin remote is refused before init" \
  "$([[ $rc -ne 0 ]] && grep -q "registered to a repository outside devantler-tech" <<<"$out" && echo yes || echo no)" \
  "rc=$rc $out"

# Round 7 of review on #3625.
# 6. An added submodule whose path begins with a space keeps it through every path consumer.
c63="$tmp/c63"
mk_super "$c63"
c63_from="$(git -C "$c63/super" rev-parse HEAD)"
git config --file "$GIT_CONFIG_GLOBAL" "url.$c63/remote-sub.insteadOf" https://github.com/devantler-tech/remote-sub-c63
(
  cd "$c63/super"
  git config -f .gitmodules "submodule.leading.path" " leading"
  git config -f .gitmodules "submodule.leading.url" https://github.com/devantler-tech/remote-sub-c63
  git update-index --add --cacheinfo "160000,$(git -C "$c63/remote-sub" rev-parse HEAD), leading"
  git add .gitmodules
  git commit -q -m "add a submodule whose path starts with a space"
)
out="$(cd "$c63/super" && "$helper" --sync "$c63_from" 2>&1)" && rc=0 || rc=$?
report "sync: an added submodule path with a leading space is populated" \
  "$([[ $rc -eq 0 && -f "$c63/super/ leading/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# 7. An added path spelled as pathspec magic populates only itself, never another registration.
c64="$tmp/c64"
mk_super "$c64"
git init -q "$c64/foreign"
(
  cd "$c64/foreign"
  echo foreign >file.txt
  git add file.txt
  git commit -q -m init
  cd "$c64/super"
  git config -f .gitmodules submodule.foreign.path foreign
  git config -f .gitmodules submodule.foreign.url "$c64/foreign"
  git update-index --add --cacheinfo "160000,$(git -C "$c64/foreign" rev-parse HEAD),foreign"
  git add .gitmodules
  git commit -q -m "register a submodule outside the portfolio, never initialised"
)
c64_from="$(git -C "$c64/super" rev-parse HEAD)"
git config --file "$GIT_CONFIG_GLOBAL" "url.$c64/remote-sub.insteadOf" https://github.com/devantler-tech/remote-sub-c64
(
  cd "$c64/super"
  git config -f .gitmodules "submodule.magic.path" ':(glob)*'
  git config -f .gitmodules "submodule.magic.url" https://github.com/devantler-tech/remote-sub-c64
  git update-index --add --cacheinfo "160000,$(git -C "$c64/remote-sub" rev-parse HEAD),:(glob)*"
  git add .gitmodules
  git commit -q -m "add a submodule whose path is pathspec magic"
)
out="$(cd "$c64/super" && "$helper" --sync "$c64_from" 2>&1)" && rc=0 || rc=$?
report "sync: a pathspec-magic path never initialises another submodule" \
  "$([[ -z "$(ls -A "$c64/super/foreign" 2>/dev/null)" ]] && echo yes || echo no)" "rc=$rc $out"

# Round 8 of review on #3625.
# 8. An added submodule whose path contains a newline is preserved without record splitting.
c65="$tmp/c65"
mk_super "$c65"
c65_from="$(git -C "$c65/super" rev-parse HEAD)"
git config --file "$GIT_CONFIG_GLOBAL" "url.$c65/remote-sub.insteadOf" https://github.com/devantler-tech/remote-sub-c65
nl_path=$'path\nwith\nnewline'
(
  cd "$c65/super"
  git config -f .gitmodules "submodule.nl.path" "$nl_path"
  git config -f .gitmodules "submodule.nl.url" https://github.com/devantler-tech/remote-sub-c65
  git update-index --add --cacheinfo "160000,$(git -C "$c65/remote-sub" rev-parse HEAD),$nl_path"
  git add .gitmodules
  git commit -q -m "add a submodule whose path has a newline"
)
out="$(cd "$c65/super" && "$helper" --sync "$c65_from" 2>&1)" && rc=0 || rc=$?
report "sync: a submodule path with a newline is populated whole" \
  "$([[ $rc -eq 0 && -f "$c65/super/$nl_path/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"
check_out="$(cd "$c65/super" && "$helper" --check 2>&1)" && check_rc=0 || check_rc=$?
report "check: a populated submodule with a newline passes worktree isolation check" \
  "$([[ $check_rc -eq 0 ]] && echo yes || echo no)" "rc=$check_rc $check_out"

# 9. A removed submodule replaced by a tracked symlink pointing to another repo is not flagged as .git residue
c66="$tmp/c66"
mk_super "$c66"
(
  cd "$c66/super"
  git submodule add -q ../remote-sub sub-target
  git submodule add -q ../remote-sub sub-old
  git commit -q -m "add two submodules"
)
c66_from="$(git -C "$c66/super" rev-parse HEAD)"
(
  cd "$c66/super"
  git rm -q sub-old
  git config -f .gitmodules --remove-section submodule.sub-old 2>/dev/null || true
  rm -rf .git/modules/sub-old sub-old
  ln -s sub-target sub-old
  git add sub-old .gitmodules
  git commit -q -m "replace sub-old with symlink to sub-target"
)
out="$(cd "$c66/super" && "$helper" --sync "$c66_from" 2>&1)" && rc=0 || rc=$?
report "sync: removed submodule replaced by symlink to another repo is clean" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"

# 10. Abort during sync preserves failure exit code
c67="$tmp/c67"
mk_super "$c67"
c67_from="$(git -C "$c67/super" rev-parse HEAD)"
(
  cd "$c67/super"
  git rm -q sub
  git config -f .gitmodules --remove-section submodule.sub 2>/dev/null || true
  git add .gitmodules
  git commit -q -m "remove sub"
  mkdir -p sub
  echo "dirty" >sub/untracked.txt
)
out="$(cd "$c67/super" && "$helper" --sync "$c67_from" 2>&1)" && rc=0 || rc=$?
report "sync: abort on dirty removed submodule preserves non-zero exit code" \
  "$([[ $rc -ne 0 ]] && grep -q "still holds content HEAD does not track" <<<"$out" && echo yes || echo no)" \
  "rc=$rc $out"

# monorepo#3011 — an unregistered-path refusal names the repository whose `.gitmodules` it read.
# Run from inside a submodule, the helper re-roots to THAT repository, so a path the superproject
# registers reads as unregistered; the refusal must say where it looked and name the superproject.
c68="$tmp/c68"
mk_super "$c68"
(cd "$c68/super" && git submodule update -q --init sub)
c68_super="$(real_dir "$c68/super")"
c68_sub="$(real_dir "$c68/super/sub")"
out="$(cd "$c68/super/sub" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report \
  "#3011: run from inside a submodule, the refusal names that repository and its superproject, and exits 2 (usage)" \
  "$([[ $rc -eq 2 ]] && grep -qF "in '$c68_sub/.gitmodules'" <<<"$out" &&
    grep -qF "itself a submodule of '$c68_super'" <<<"$out" && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c68/super" && "$helper" no-such-sub 2>&1)" && rc=0 || rc=$?
report "#3011: run from the superproject, the refusal names its .gitmodules and no parent" \
  "$([[ $rc -eq 1 ]] && grep -qF "in '$c68_super/.gitmodules'" <<<"$out" &&
    ! grep -q "itself a submodule" <<<"$out" && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c68/super" && "$helper" --advance no-such-sub 2>&1)" && rc=0 || rc=$?
report "#3011: --advance's unregistered-path refusal names the repository it read" \
  "$([[ $rc -eq 1 ]] && grep -qF "in '$c68_super/.gitmodules'" <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# monorepo#3627 — exit 1 is a FINDING (the tree is wrong) and exit 2 is UNKNOWN (usage error or a
# failed read), per `.claude/scripts/AGENTS.md`. One of each per mode; the findings above that assert
# only "non-zero" are pinned to 1 here so a regression to a blanket exit cannot pass.
c69="$tmp/c69"
mk_super "$c69"
git -C "$c69/super" submodule deinit -q -f sub
c69_no_git="$tmp/c69-no-git"
mkdir -p "$c69_no_git"
# Optional EXPECT_TEXT: the case also requires that diagnostic, so an earlier refusal with the same
# exit status cannot satisfy it ("prove a negative control fires for the right reason").
exit_case() {
  local name=$1 want=$2 dir=$3
  shift 3
  local got=0 text ok=no
  text="$(cd "$dir" && "$helper" "$@" 2>&1)" || got=$?
  if [[ $got -eq $want ]] && { [[ -z "${EXPECT_TEXT:-}" ]] || grep -qF -- "$EXPECT_TEXT" <<<"$text"; }; then ok=yes; fi
  report "#3627: $name exits $want" "$ok" "rc=$got $text"
}
exit_case "no arguments (usage)" 2 "$c69/super"
exit_case "outside any git repository" 2 "$c69_no_git" sub
exit_case "init: unregistered path (finding)" 1 "$c69/super" no-such-sub
exit_case "--advance with no path (usage)" 2 "$c69/super" --advance
exit_case "--advance: unpopulated submodule (finding)" 1 "$c69/super" --advance sub
exit_case "--sync with no commit (usage)" 2 "$c69/super" --sync
exit_case "--sync: a from-sha that is not a commit (failed read)" \
  2 "$c69/super" --sync 0000000000000000000000000000000000000000
exit_case "--check outside any git repository (failed read)" 2 "$c69_no_git" --check

# Codex on #3724: a `.gitmodules` git cannot parse enumerated zero submodules, and `--check` exited 0
# having examined none. Every mode must return UNKNOWN instead; so must an unreadable file, which
# `git config` reports with the same exit 1 as "no submodules".
c70="$tmp/c70"
mk_super "$c70"
printf '[submodule "sub"\n\tpath = sub\n' >"$c70/super/.gitmodules"
exit_case "--check: a .gitmodules git cannot parse (failed read)" 2 "$c70/super" --check
exit_case "--all: a .gitmodules git cannot parse (failed read)" 2 "$c70/super" --all
exit_case "init: a .gitmodules git cannot parse (failed read)" 2 "$c70/super" sub
if [[ "$(id -u)" -ne 0 ]]; then
  git -C "$c70/super" checkout -q -- .gitmodules
  chmod 000 "$c70/super/.gitmodules"
  exit_case "--check: an unreadable .gitmodules (failed read)" 2 "$c70/super" --check
  chmod 644 "$c70/super/.gitmodules"
else
  echo "NOTE: unreadable-.gitmodules case not run as root (root reads a mode-000 file)"
fi
# Codex on #3724: a tracked .gitmodules deleted from the working tree must not read as "no submodules",
# whether the deletion is unstaged (the index still tracks it) or staged (HEAD still does).
git -C "$c70/super" checkout -q -- .gitmodules
rm "$c70/super/.gitmodules"
exit_case "--check: a tracked .gitmodules missing from the working tree (failed read)" 2 "$c70/super" --check
git -C "$c70/super" rm -q --cached .gitmodules
exit_case "--check: a .gitmodules removed from the index but tracked at HEAD (failed read)" 2 "$c70/super" --check
c72="$tmp/c72"
git init -q "$c72"
git -C "$c72" commit -q --allow-empty -m "no submodules"
exit_case "--check: a repository that never had a .gitmodules" 0 "$c72" --check
# Codex on #3724, round 4: a read that comes back EMPTY (git config exit 1) beside recorded submodules
# is unproven whatever caused it (an emptied file here; an unreadable target or a redirected HEAD in
# review). The positive control is the index: it still records the gitlink, so this is UNKNOWN.
c74="$tmp/c74"
mk_super "$c74"
printf '# emptied\n' >"$c74/super/.gitmodules"
exit_case "--check: .gitmodules registers nothing while the index records a gitlink (failed read)" \
  2 "$c74/super" --check
exit_case "init: .gitmodules registers nothing while the index records a gitlink (failed read)" 2 "$c74/super" sub

# Codex on #3724, round 4: a failed superproject lookup must not read as "top-level repository".
c75_shim="$tmp/c75-shim"
mkdir -p "$c75_shim"
c75_git="$(command -v git)"
cat >"$c75_shim/git" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == "rev-parse --show-superproject-working-tree" ]]; then exit 128; fi
exec "$c75_git" "\$@"
EOF
chmod +x "$c75_shim/git"
out="$(cd "$c69/super" && PATH="$c75_shim:$PATH" "$helper" no-such-sub 2>&1)" && rc=0 || rc=$?
report "#3627: an unregistered path whose superproject lookup fails exits 2" \
  "$([[ $rc -eq 2 ]] && grep -q "cannot tell whether" <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# Codex on #3724: when repair cannot resolve the superproject's gitdir, errexit used to end the run
# with git's own status (128). A shim fails exactly that read, so repair must report UNKNOWN (2).
c73="$tmp/c73"
mk_super "$c73"
c73_shim="$tmp/c73-shim"
mkdir -p "$c73_shim"
c73_git="$(command -v git)"
cat >"$c73_shim/git" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == "rev-parse --path-format=absolute --git-common-dir" ]]; then exit 128; fi
exec "$c73_git" "\$@"
EOF
chmod +x "$c73_shim/git"
out="$(cd "$c73/super" && PATH="$c73_shim:$PATH" "$helper" sub 2>&1)" && rc=0 || rc=$?
report "#3627: repair: an unreadable superproject gitdir exits 2" \
  "$([[ $rc -eq 2 ]] && grep -q "cannot resolve the superproject's gitdir" <<<"$out" && echo yes || echo no)" \
  "rc=$rc $out"

# Codex on #3724: a registered, populated path whose gitlink HEAD no longer records is a confirmed
# inconsistency (a finding, exit 1), not a failed read.
c71="$tmp/c71"
mk_super "$c71"
(cd "$c71/super" && git rm -q --cached sub && git commit -q -m "drop the gitlink, keep the registration")
EXPECT_TEXT="no gitlink recorded for 'sub' at HEAD" \
  exit_case "--advance: registered path with no gitlink at HEAD (finding)" 1 "$c71/super" --advance sub
out="$(cd "$c67/super" && "$helper" --sync "$c67_from" 2>&1)" && rc=0 || rc=$?
report "#3627: --sync: residue in a removed submodule (finding) exits 1" \
  "$([[ $rc -eq 1 ]] && echo yes || echo no)" "rc=$rc $out"

# monorepo#3725 — the probe tells a CONFIRMED break or wrong repository (exit 1) from a read that
# failed (exit 2, UNKNOWN): a 1 tells the caller to repair, which cannot help when the probe merely
# could not look. Each failed read is injected with a PATH shim that fails exactly one git invocation,
# so these cases hold as root too. A clean control runs first, so the shims are what changes the result.
c76="$tmp/c76"
mk_super "$c76"
git -C "$c76/super/sub" worktree add -q --detach "$c76/live-wt"
c76_git="$(command -v git)"
# fail_shim <name> <bash condition on the git arguments> — prints a PATH dir whose git exits 128 when
# the condition holds and runs the real git otherwise.
fail_shim() {
  local dir="$tmp/$1-shim"
  mkdir -p "$dir"
  cat >"$dir/git" <<EOF
#!/usr/bin/env bash
if $2; then exit 128; fi
exec "$c76_git" "\$@"
EOF
  chmod +x "$dir/git"
  printf '%s' "$dir"
}
# probe_run <shim dir or ""> <dir> <args...> — runs the helper there, setting `out` and `rc`.
probe_run() {
  local shim=$1 dir=$2
  shift 2
  rc=0
  out="$(cd "$dir" && PATH="${shim:+$shim:}$PATH" "$helper" "$@" 2>&1)" || rc=$?
}
probe_run "" "$c76/super" --check
report "#3725 control: the fixture with a live linked worktree passes --check" \
  "$([[ $rc -eq 0 ]] && grep -q 'sub — isolated' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# shellcheck disable=SC2016 # the shim expands the condition, not this shell
c76_top="$(fail_shim c76-top '[[ "$1" == -C && "$2" == sub && "$3 $4" == "rev-parse --show-toplevel" ]]')"
probe_run "$c76_top" "$c76/super" --check
report "#3725: --check: a failed top-level read exits 2 as UNKNOWN, not ISOLATION BROKEN" \
  "$([[ $rc -eq 2 ]] && grep -q 'sub — ISOLATION UNKNOWN: git cannot resolve its top level' <<<"$out" &&
    ! grep -q 'ISOLATION BROKEN' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
probe_run "$c76_top" "$c76/super" sub
report "#3725: init: a failed top-level read after repair exits 2" \
  "$([[ $rc -eq 2 ]] && grep -q "could not verify that 'sub' is isolated after repair" <<<"$out" &&
    echo yes || echo no)" "rc=$rc $out"
probe_run "$c76_top" "$c76/super" --advance sub
report "#3725: --advance: a failed top-level read exits 2" \
  "$([[ $rc -eq 2 ]] && grep -q "could not verify that 'sub' is isolated — refusing to advance" <<<"$out" &&
    echo yes || echo no)" "rc=$rc $out"

# shellcheck disable=SC2016 # the shim expands the condition, not this shell
c76_wt="$(fail_shim c76-wt '[[ "$1" == -C && "$2" == */live-wt && "$3 $4" == "rev-parse --show-toplevel" ]]')"
probe_run "$c76_wt" "$c76/super" --check
report "#3725: --check: a linked worktree git cannot read exits 2 and names it" \
  "$([[ $rc -eq 2 ]] && grep -q "ISOLATION UNKNOWN: existing linked worktree '.*live-wt' cannot be read" <<<"$out" &&
    ! grep -q 'ISOLATION BROKEN' <<<"$out" && ! grep -q 'sub — isolated' <<<"$out" && echo yes || echo no)" \
  "rc=$rc $out"

# shellcheck disable=SC2016 # the shim expands the condition, not this shell
c76_origin="$(fail_shim c76-origin '[[ "$1" == -C && "$2" == ./sub && "$3 $4" == "remote get-url" ]]')"
probe_run "$c76_origin" "$c76/super" --check
report "#3725: --check: a failed origin read exits 2, not WRONG REPOSITORY" \
  "$([[ $rc -eq 2 ]] && grep -q 'sub — UNKNOWN: a git read failed while checking which repository it is' <<<"$out" &&
    ! grep -q 'WRONG REPOSITORY' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
probe_run "$c76_origin" "$c76/super" sub
report "#3725: init: a failed origin read refuses the repair with exit 2" \
  "$([[ $rc -eq 2 ]] && grep -q "could not read which repository 'sub' is — refusing to repair it" <<<"$out" &&
    echo yes || echo no)" "rc=$rc $out"

# shellcheck disable=SC2016 # the shim expands the condition, not this shell
c76_add="$(fail_shim c76-add '[[ "$1" == -C && "$3 $4" == "worktree add" ]]')"
probe_run "$c76_add" "$c76/super" --check
report "#3725: --check: a probe worktree that cannot be created exits 2" \
  "$([[ $rc -eq 2 ]] && grep -q 'sub — ISOLATION UNKNOWN: could not create a probe worktree' <<<"$out" &&
    echo yes || echo no)" "rc=$rc $out"

# Confirmed problems keep exit 1. A foreign origin is the WRONG repository:
c77="$tmp/c77"
mk_super "$c77"
git init -q "$c77/other-repo"
git -C "$c77/super/sub" remote set-url origin "$c77/other-repo"
EXPECT_TEXT="sub — WRONG REPOSITORY" exit_case "--check: a foreign origin (finding, #3725)" 1 "$c77/super" --check
# A core.worktree in the SHARED config that names nothing: the main checkout still resolves through
# its own config.worktree, but every new worktree inherits the dangling value. That is a confirmed
# break that repair fixes, so it stays 1 — and the probe's own entry is not swept as an unread sibling.
c78="$tmp/c78"
mk_super "$c78"
c78_m="$c78/super/.git/modules/sub"
git config -f "$c78_m/config" extensions.worktreeConfig true
git config -f "$c78_m/config.worktree" core.worktree "$(real_dir "$c78/super/sub")"
git config -f "$c78_m/config" core.worktree "$tmp/c78-does-not-exist"
probe_run "" "$c78/super" --check
report "#3725: --check: a dangling shared core.worktree is a confirmed break (exit 1)" \
  "$([[ $rc -eq 1 ]] && grep -q 'sub — ISOLATION BROKEN: .*dangling core.worktree' <<<"$out" &&
    ! grep -q 'probe-iso' <<<"$out" && echo yes || echo no)" "rc=$rc $out"
shopt -s nullglob
c78_left=("$c78_m/worktrees"/probe-iso-*)
shopt -u nullglob
report "#3725: --check: that probe still removes its own admin entry" \
  "$([[ ${#c78_left[@]} -eq 0 ]] && echo yes || echo no)" "leftover=${c78_left[*]:-none}"
probe_run "" "$c78/super" sub
report "#3725: init repairs it, and --check then passes" \
  "$([[ $rc -eq 0 ]] && (cd "$c78/super" && "$helper" --check >/dev/null 2>&1) && echo yes || echo no)" "rc=$rc $out"

# With one submodule broken and another unread, the confirmed finding outranks UNKNOWN and both are
# reported.
c79="$tmp/c79"
mk_super "$c79"
(cd "$c79/super" && git submodule add -q ../remote-sub sub2 && git commit -q -m "add sub2")
git init -q "$c79/collider"
git config -f "$c79/super/.git/modules/sub/config" core.worktree "$(real_dir "$c79/collider")"
# shellcheck disable=SC2016 # the shim expands the condition, not this shell
c79_top="$(fail_shim c79-top '[[ "$1" == -C && "$2" == sub2 && "$3 $4" == "rev-parse --show-toplevel" ]]')"
probe_run "$c79_top" "$c79/super" --check
report "#3725: --check: a confirmed break outranks an unread submodule (exit 1, both reported)" \
  "$([[ $rc -eq 1 ]] && grep -q 'sub — ISOLATION BROKEN' <<<"$out" &&
    grep -q 'sub2 — ISOLATION UNKNOWN' <<<"$out" && echo yes || echo no)" "rc=$rc $out"

# A core.worktree naming nothing in the main checkout's own config: git cannot resolve its top level,
# so --check cannot compare anything — UNKNOWN. When only the last component is missing git still reads
# the gitdir, and init mode repairs it.
c80b="$tmp/c80b"
mk_super "$c80b"
git config -f "$c80b/super/.git/modules/sub/config" core.worktree "$tmp/c80b-does-not-exist"
EXPECT_TEXT="ISOLATION UNKNOWN: git cannot resolve its top level" \
  exit_case "--check: git cannot resolve a dangling main checkout (failed read, #3725)" 2 "$c80b/super" --check
EXPECT_TEXT="sub — isolated" \
  exit_case "init: repairs a dangling main checkout git can still read (#3725)" 0 "$c80b/super" sub
# With its parent missing too, every git command there fails, so git cannot read the submodule at all.
# Init mode used to end on git's own status (128), with no message.
c80="$tmp/c80"
mk_super "$c80"
git config -f "$c80/super/.git/modules/sub/config" core.worktree "$tmp/c80-does-not-exist/sub"
EXPECT_TEXT="ISOLATION UNKNOWN: git cannot resolve its top level" \
  exit_case "--check: git cannot read the submodule at all (failed read, #3725)" 2 "$c80/super" --check
EXPECT_TEXT="git cannot read a gitdir for 'sub'" \
  exit_case "init: git cannot read the submodule at all (failed read, #3725)" 2 "$c80/super" sub

# Reads that failed SILENTLY before #3725 — each of these passed --check (exit 0) having examined
# nothing. Permission-based, so each runs only where the mode is enforced (not as root).
c81="$tmp/c81"
mk_super "$c81"
git -C "$c81/super/sub" worktree add -q --detach "$c81/live-wt"
c81_rec="$c81/super/.git/modules/sub/worktrees/live-wt/gitdir"
chmod 000 "$c81_rec"
if cat "$c81_rec" >/dev/null 2>&1; then
  echo "SKIP: #3725 unreadable worktree record — this platform can still read a mode-000 file"
else
  # The empty read made the sweep compare the CURRENT directory with itself and pass.
  EXPECT_TEXT="cannot read where linked worktree entry" \
    exit_case "--check: a linked worktree record that cannot be read (failed read)" 2 "$c81/super" --check
fi
chmod 644 "$c81_rec"
c81_list="$c81/super/.git/modules/sub/worktrees"
chmod 0300 "$c81_list"
if ls "$c81_list" >/dev/null 2>&1; then
  echo "SKIP: #3725 unreadable worktree list — this platform can still list a mode-0300 directory"
else
  # An unreadable list globbed to nothing, which read as "no linked worktrees".
  EXPECT_TEXT="cannot list its linked worktrees" \
    exit_case "--check: a linked worktree list that cannot be listed (failed read)" 2 "$c81/super" --check
fi
chmod 755 "$c81_list"
chmod 000 "$c81/super/sub"
if ls -A "$c81/super/sub" >/dev/null 2>&1; then
  echo "SKIP: #3725 unreadable submodule — this platform can still list a mode-000 directory"
else
  # It read as an uninitialised submodule, and was skipped without a word.
  EXPECT_TEXT="sub — ISOLATION UNKNOWN: cannot list its directory" \
    exit_case "--check: a submodule directory that cannot be listed (failed read)" 2 "$c81/super" --check
  EXPECT_TEXT="cannot list 'sub' — refusing to repair or populate" \
    exit_case "init: a submodule directory that cannot be listed (failed read)" 2 "$c81/super" sub
fi
chmod 755 "$c81/super/sub"

# --- Shared object store (monorepo#3431): a linked worktree borrows the main checkout's objects
# instead of cloning the submodule again, and the store it borrows from never prunes.
alternates_of() { cat "$1/objects/info/alternates" 2>/dev/null || true; }

# A fixture where the worktree's pin (B) is in the store but will later become unreachable there.
#
# The submodule is registered by a file:// URL, not a path: git copies every object when it clones
# from a plain local path, so nothing would be borrowed and the cases below would pass on a checkout
# that never depended on the store. A URL goes through the same transfer a real remote does, which
# sends only what the store lacks.
mk_borrow_fixture() {
  local root="$1"
  mk_super "$root" file
  (
    cd "$root/remote-sub"
    echo second >second.txt
    git add second.txt
    git commit -q -m second
  )
  (
    cd "$root/super/sub"
    git fetch -q origin
  )
  git -C "$root/super" worktree add -q "$root/super-wt" -b wt
  (
    cd "$root/super-wt"
    git update-index --cacheinfo "160000,$(git -C "$root/remote-sub" rev-parse HEAD),sub"
    git commit -q -m "pin sub to second"
  )
}

# Make the pinned commit unreachable in the store, then run the store's ordinary housekeeping.
store_forgets_pin_and_collects() {
  local store="$1"
  git --git-dir="$store" update-ref -d refs/remotes/origin/main
  git --git-dir="$store" reflog expire --expire=now --all
  git --git-dir="$store" gc -q
}

c90="$tmp/c90"
mk_borrow_fixture "$c90"
c90_store="$(real_dir "$c90/super/.git/modules/sub")"
c90_pin="$(git -C "$c90/remote-sub" rev-parse HEAD)"
# A store configured to prune at once is the worst case the guard has to override.
git --git-dir="$c90_store" config gc.pruneExpire now
out="$(cd "$c90/super-wt" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "shared store: linked-worktree init exits 0" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "$out"
c90_git_dir="$(cd "$c90/super-wt/sub" && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
report "shared store: the worktree's submodule keeps its own repository" \
  "$([[ "$c90_git_dir" == *"/worktrees/"*"/modules/sub" ]] && echo yes || echo no)" "$c90_git_dir"
report "shared store: it borrows from the main checkout's store" \
  "$([[ -n "$c90_git_dir" && "$(real_dir "$(dirname "$(alternates_of "$c90_git_dir")")")" == "$c90_store" ]] &&
    echo yes || echo no)" \
  "alternates=$(alternates_of "$c90_git_dir") store=$c90_store"
report "shared store: the store is set never to prune" \
  "$([[ "$(git --git-dir="$c90_store" config --get gc.pruneExpire)" == never ]] && echo yes || echo no)"
report "shared store: the pinned commit is borrowed, not copied" \
  "$([[ -n "$c90_git_dir" && ! -e "$c90_git_dir/objects/${c90_pin:0:2}/${c90_pin:2}" &&
    "$(git -C "$c90/super-wt/sub" count-objects -v | sed -n 's/^count: //p')" == 0 ]] && echo yes || echo no)" \
  "$(git -C "$c90/super-wt/sub" count-objects -v 2>&1 | tr '\n' ' ')"
report "shared store: the checkout is at its pin with its files" \
  "$([[ "$(git -C "$c90/super-wt/sub" rev-parse HEAD)" == "$c90_pin" && -f "$c90/super-wt/sub/second.txt" ]] &&
    echo yes || echo no)"
out="$(cd "$c90/super-wt" && "$helper" --check 2>&1)" && rc=0 || rc=$?
report "shared store: --check still reports the borrower isolated" \
  "$([[ $rc -eq 0 ]] && grep -q 'sub — isolated' <<<"$out" && echo yes || echo no)" "$out"
store_forgets_pin_and_collects "$c90_store"
report "shared store: the borrower survives housekeeping in the store" \
  "$(git -C "$c90/super-wt/sub" cat-file -e "$c90_pin^{tree}" 2>/dev/null &&
    git -C "$c90/super-wt/sub" fsck --connectivity-only >/dev/null 2>&1 && echo yes || echo no)"

# Negative control: the same housekeeping WITHOUT the guard does break a borrower, so the case above
# passes because of the setting and not because nothing was collected.
c91="$tmp/c91"
mk_borrow_fixture "$c91"
c91_store="$(real_dir "$c91/super/.git/modules/sub")"
c91_pin="$(git -C "$c91/remote-sub" rev-parse HEAD)"
(cd "$c91/super-wt" && "$helper" sub >/dev/null 2>&1) || true
git --git-dir="$c91_store" config gc.pruneExpire now
store_forgets_pin_and_collects "$c91_store"
report "shared store: without the guard the same housekeeping breaks a borrower (negative control)" \
  "$(git -C "$c91/super-wt/sub" cat-file -e "$c91_pin^{tree}" 2>/dev/null && echo no || echo yes)"

# The main checkout is the store: it never borrows from itself.
c92="$tmp/c92"
mk_super "$c92"
git -C "$c92/super" submodule deinit -q -f sub
rm -rf "$c92/super/.git/modules/sub"
out="$(cd "$c92/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "shared store: a main checkout clones in full" \
  "$([[ $rc -eq 0 && -z "$(alternates_of "$c92/super/.git/modules/sub")" ]] && echo yes || echo no)" "$out"

# No store to borrow from: a plain full clone, not a failure.
c93="$tmp/c93"
mk_super "$c93"
git -C "$c93/super" submodule deinit -q -f sub
rm -rf "$c93/super/.git/modules/sub"
git -C "$c93/super" worktree add -q "$c93/super-wt" -b wt
out="$(cd "$c93/super-wt" && "$helper" sub 2>&1)" && rc=0 || rc=$?
c93_git_dir="$(cd "$c93/super-wt/sub" && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
report "shared store: with no store, a linked worktree clones in full" \
  "$([[ $rc -eq 0 && -n "$c93_git_dir" && -z "$(alternates_of "$c93_git_dir")" && -f "$c93/super-wt/sub/file.txt" ]] &&
    echo yes || echo no)" "$out"

# The opt-out keeps today's behaviour.
c94="$tmp/c94"
mk_super "$c94"
git -C "$c94/super" worktree add -q "$c94/super-wt" -b wt
out="$(cd "$c94/super-wt" && SUBMODULE_INIT_NO_SHARED_STORE=1 "$helper" sub 2>&1)" && rc=0 || rc=$?
c94_git_dir="$(cd "$c94/super-wt/sub" && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
report "shared store: SUBMODULE_INIT_NO_SHARED_STORE=1 clones in full" \
  "$([[ $rc -eq 0 && -n "$c94_git_dir" && -z "$(alternates_of "$c94_git_dir")" ]] && echo yes || echo no)" "$out"
report "shared store: the opt-out leaves the store's settings alone" \
  "$([[ -z "$(git --git-dir="$c94/super/.git/modules/sub" config --get gc.pruneExpire 2>/dev/null || true)" ]] &&
    echo yes || echo no)"

# An inherited git location variable can aim the lookup at another checkout's store, so the lookup
# answers nothing then. Asked directly, in a worktree that has not cloned the submodule yet; the
# first case is the control that the same call does name the store when nothing is inherited.
c95="$tmp/c95"
mk_super "$c95"
git -C "$c95/super" worktree add -q "$c95/super-wt" -b wt
store_lookup() (
  # shellcheck source=/dev/null
  . "$helper" >/dev/null 2>&1
  cd "$c95/super-wt" && shared_object_store sub
)
report "shared store: the lookup names the main checkout's store (control)" \
  "$([[ "$(real_dir "$(store_lookup)")" == "$(real_dir "$c95/super/.git/modules/sub")" ]] && echo yes || echo no)" \
  "$(store_lookup 2>&1)"
for var in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR; do
  # shellcheck disable=SC2016 # the inner shell expands $1 and $2, not this one
  report "shared store: an inherited $var means no borrowing" \
    "$([[ -z "$(env "$var=$c95/super/.git" \
      bash -c '. "$1" >/dev/null 2>&1; cd "$2" && shared_object_store sub' _ "$helper" "$c95/super-wt")" ]] &&
      echo yes || echo no)"
done

# 96. Path spelling. `./sub`, `sub/` and an absolute path naming the same registered submodule all work.
# A literal-string registration check used to refuse the first and third with exit 1, "not a registered
# submodule", a false finding about a registered path. A path registered in no spelling is still refused.
c96="$tmp/c96"
mk_super "$c96"
git -C "$c96/super" submodule deinit -q -f sub
rm -rf "$c96/super/.git/modules/sub"
out="$(cd "$c96/super" && "$helper" ./sub 2>&1)" && rc=0 || rc=$?
report "path spelling: './sub' populates the registered submodule" \
  "$([[ $rc -eq 0 && -f "$c96/super/sub/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c96/super" && "$helper" "$(real_dir "$c96/super")/sub" 2>&1)" && rc=0 || rc=$?
report "path spelling: an absolute path inside the superproject is accepted" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c96/super" && "$helper" sub/ 2>&1)" && rc=0 || rc=$?
report "path spelling: a trailing slash is accepted" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c96/super" && "$helper" ./not-a-submodule 2>&1)" && rc=0 || rc=$?
report "path spelling: a path registered in no spelling is still refused (negative control)" \
  "$([[ $rc -eq 1 ]] && echo yes || echo no)" "rc=$rc $out"
# The same absolute path reached through a symlinked alias of the superproject root names the same
# submodule; only its parent is spelled differently from the physical root.
ln -s "$c96/super" "$c96/alias"
out="$(cd "$c96/super" && "$helper" "$c96/alias/sub" 2>&1)" && rc=0 || rc=$?
report "path spelling: an absolute path through a symlinked alias of the root is accepted" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c96/super" && "$helper" "$c96/alias/not-a-submodule" 2>&1)" && rc=0 || rc=$?
report "path spelling: an unregistered path through the alias is still refused (negative control)" \
  "$([[ $rc -eq 1 ]] && echo yes || echo no)" "rc=$rc $out"

# 96b. A registered path with a `..` component passes the literal registration check, and joined onto a
# linked worktree's module directory it names a directory outside `modules`, which the interrupted-populate
# cleanup would delete. It is refused (exit 1) before anything is touched; the directory it names survives.
c96b="$tmp/c96b"
mk_super "$c96b"
git -C "$c96b/super" config -f .gitmodules submodule.escape.path 'x/../../escape'
git -C "$c96b/super" config -f .gitmodules submodule.escape.url ../remote-sub
git -C "$c96b/super" commit -q -am "register an escaping path"
git -C "$c96b/super" worktree add -q "$c96b/super-wt" -b wt
c96b_gitdir="$(git -C "$c96b/super-wt" rev-parse --path-format=absolute --git-dir)"
mkdir -p "$c96b_gitdir/escape"
out="$(cd "$c96b/super-wt" && "$helper" 'x/../../escape' 2>&1)" && rc=0 || rc=$?
report \
  "path safety: a registered path with a '..' component is refused (exit 1) and nothing outside modules is removed" \
  "$([[ $rc -eq 1 && "$out" == *"'..' component"* && -d "$c96b_gitdir/escape" ]] && echo yes || echo no)" "rc=$rc $out"

# 97. An interrupted populate can leave a module directory with no HEAD (a SIGTERM leaves it empty). In a
# LINKED worktree that directory is this worktree's own, so the next populate clears it and completes; a
# retry is not blocked by a leftover git cannot resume. The same leftover in the MAIN checkout is the
# SHARED store, which is never cleared: the populate refuses with UNKNOWN (2) and leaves it in place.
c97="$tmp/c97"
mk_super "$c97"
git -C "$c97/super" worktree add -q "$c97/super-wt" -b wt
c97_gitdir="$(git -C "$c97/super-wt" rev-parse --path-format=absolute --git-dir)"
# It can hold the repository of a submodule named `sub/<name>`, which must not go with it.
git clone -q --bare "$c97/remote-sub" "$c97_gitdir/modules/sub/other"
out="$(cd "$c97/super-wt" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "incomplete module: one that holds another repository is kept (UNKNOWN, exit 2)" \
  "$([[ $rc -eq 2 && "$out" == *"holds another repository"* && -f "$c97_gitdir/modules/sub/other/HEAD" ]] &&
    echo yes || echo no)" "rc=$rc $out"
mv "$c97_gitdir/modules/sub/other" "$c97/other"
mkdir -p "$c97_gitdir/modules/sub/objects/pack"
out="$(cd "$c97/super-wt" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "incomplete module: a linked worktree clears its own module directory without a HEAD and populates" \
  "$([[ $rc -eq 0 && -f "$c97/super-wt/sub/file.txt" && -f "$c97_gitdir/modules/sub/HEAD" ]] && echo yes || echo no)" \
  "rc=$rc $out"
c97m="$tmp/c97m"
mk_super "$c97m"
git -C "$c97m/super" submodule deinit -q -f sub
rm -rf "$c97m/super/.git/modules/sub"
mkdir -p "$c97m/super/.git/modules/sub"
out="$(cd "$c97m/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "incomplete module: the main checkout's shared store is never cleared (UNKNOWN, exit 2, directory kept)" \
  "$([[ $rc -eq 2 && -d "$c97m/super/.git/modules/sub" ]] && echo yes || echo no)" "rc=$rc $out"

# 97b. Git names a module directory after the submodule's NAME, which can differ from its path. The leftover
# an interrupted populate left under that name is the one cleared; looking under the path found nothing and
# git then failed on every retry.
c97n="$tmp/c97n"
mkdir -p "$c97n"
git init -q "$c97n/remote-sub"
git -C "$c97n/remote-sub" commit -q --allow-empty -m init
echo seed >"$c97n/remote-sub/file.txt"
git -C "$c97n/remote-sub" add file.txt
git -C "$c97n/remote-sub" commit -q -m seed
git init -q "$c97n/super"
git -C "$c97n/super" commit -q --allow-empty -m init
(cd "$c97n/super" && git submodule add -q --name named-sub ../remote-sub sub && git commit -q -m "add sub")
git -C "$c97n/super" worktree add -q "$c97n/super-wt" -b wt
c97n_gitdir="$(git -C "$c97n/super-wt" rev-parse --path-format=absolute --git-dir)"
mkdir -p "$c97n_gitdir/modules/named-sub"
out="$(cd "$c97n/super-wt" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "incomplete module: the leftover is found by the submodule's name when it differs from its path" \
  "$([[ $rc -eq 0 && -f "$c97n/super-wt/sub/file.txt" && -f "$c97n_gitdir/modules/named-sub/HEAD" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# 98. A populated checkout with tracked files missing (an interrupted checkout keeps `.git` and a partial
# tree) is NOT reported populated. Before, the non-empty `.git` skipped every content check and isolation
# alone passed it. Restoring the missing files clears the refusal.
c98="$tmp/c98"
mk_super "$c98"
out="$(cd "$c98/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "missing files: a complete populated checkout is accepted (control)" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"
rm -f "$c98/super/sub/file.txt"
out="$(cd "$c98/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "missing files: a populated checkout with tracked files missing is refused (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"tracked file(s) are missing"* ]] && echo yes || echo no)" "rc=$rc $out"
git -C "$c98/super/sub" checkout -q -- file.txt
out="$(cd "$c98/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "missing files: restoring the missing file clears the refusal" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"

# 99. A populate git cannot complete (here the registered remote does not exist) exits UNKNOWN (2) with
# this script's own line and repairs nothing. Before, git's raw status (128) ended the run without a line.
c99="$tmp/c99"
mk_super "$c99"
git -C "$c99/super" submodule deinit -q -f sub
rm -rf "$c99/super/.git/modules/sub"
git -C "$c99/super" config submodule.sub.url "$c99/does-not-exist"
out="$(cd "$c99/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "populate failure: a git failure exits UNKNOWN (2) with the script's own message" \
  "$([[ $rc -eq 2 && "$out" == *"git could not populate 'sub'"* ]] && echo yes || echo no)" "rc=$rc $out"

# 100. monorepo#5392: repair, advance and the probe read `.gitmodules` again after the startup check
# proved it. In CI that later read came back without a registered path, silently, and the path was
# refused as "not a registered submodule" (exit 1). A later read that fails or comes back empty is
# UNKNOWN (exit 2) and says what the read returned; a path a whole read does not list stays a finding.
# The shim fails only the Nth path enumeration, so the startup check (the first) still passes.
c100="$tmp/c100"
mk_super "$c100"
c100_git="$(command -v git)"
c100_n=0
# enum_shim <dir> <which enumeration fails> <what git does instead> — writes a PATH dir whose git
# counts the path enumerations and runs the replacement on the Nth.
enum_shim() {
  local dir=$1
  mkdir -p "$dir"
  cat >"$dir/git" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3 \$4 \$5" == "config -z -f .gitmodules --get-regexp" ]]; then
  n=\$(( \$(cat "$dir/count" 2>/dev/null || echo 0) + 1 ))
  echo "\$n" >"$dir/count"
  if [[ \$n -eq $2 ]]; then $3; fi
fi
exec "$c100_git" "\$@"
EOF
  chmod +x "$dir/git"
}
# enum_case <name> <want rc> <text> <which enumeration fails> <what git does instead> <args...>
enum_case() {
  local name=$1 want=$2 text=$3 nth=$4 body=$5 shim
  shift 5
  c100_n=$((c100_n + 1))
  shim="$tmp/c100-$c100_n-shim"
  enum_shim "$shim" "$nth" "$body"
  probe_run "$shim" "$c100/super" "$@"
  report "#5392: $name exits $want" \
    "$([[ $rc -eq $want ]] && grep -qF -- "$text" <<<"$out" && echo yes || echo no)" "rc=$rc $out"
}
c100_lost='exit 0'
c100_fatal="echo 'fatal: injected .gitmodules read failure' >&2; exit 128"
c100_no_match='exit 1'
enum_case "init: the counting shim alone changes nothing (control)" 0 "sub — isolated" 99 "$c100_lost" sub
enum_case "init: a later read that returns nothing, silently (the CI failure)" 2 \
  "git config exited 0 with 0 path(s) read) — nothing was concluded" 2 "$c100_lost" sub
c100_read_failed="cannot tell whether 'sub' is a registered submodule, because the .gitmodules read above failed"
enum_case "init: the refusal names the path and the mode" 2 \
  "$c100_read_failed — refusing to repair it" \
  2 "$c100_lost" sub
enum_case "init: a later read git fails reports git's error" \
  2 "fatal: injected .gitmodules read failure" 2 "$c100_fatal" sub
enum_case "init: a later read git fails names its status" \
  2 "git config exited 128 with 0 path(s) read" 2 "$c100_fatal" sub
enum_case "init: a later read that matches nothing beside a recorded gitlink" 2 \
  "git config exited 1 with 0 path(s) read, yet the index records a submodule" 2 "$c100_no_match" sub
enum_case "--advance: a later read that returns nothing, silently" \
  2 "refusing to advance it" 2 "$c100_lost" --advance sub
enum_case "--advance: a later read git fails" 2 "fatal: injected .gitmodules read failure" 2 "$c100_fatal" --advance sub
# --check reads the paths (2nd), then the probe asks whether each is registered (3rd) to check its origin.
enum_case "--check: the probe's registration read that returns nothing" 2 \
  "sub — ISOLATION UNKNOWN: could not read whether .gitmodules registers it, so its origin was not checked" \
  3 "$c100_lost" --check
# A whole read that does not list the path is still a finding, with the message it always had.
c100_missing="'no-such-sub' is not a registered submodule in '$(real_dir "$c100/super")/.gitmodules'"
EXPECT_TEXT="$c100_missing — refusing to repair" \
  exit_case "init: a path a whole read does not list (finding, #5392)" 1 "$c100/super" no-such-sub
EXPECT_TEXT="$c100_missing — refusing to advance" \
  exit_case "--advance: a path a whole read does not list (finding, #5392)" 1 "$c100/super" --advance no-such-sub
EXPECT_TEXT="'no-such-sub' is not a registered submodule in '$(real_dir "$c72")/.gitmodules' — refusing to repair" \
  exit_case "init: a repository that registers no submodules and records no gitlink (finding, #5392)" \
  1 "$c72" no-such-sub

# 101. monorepo#5392, the other modes: `--check` and `--all` list the registered paths with a later read
# of their own (the 2nd enumeration). Taken through an unchecked process substitution, a read that
# failed or came back empty listed nothing, and both exited 0 having examined or initialised nothing.
# Each must exit 2 instead. The last two cases cut the stream before git's exit status arrives (the
# shim kills the subshell that enumerates), the way a lost read looks to the reader.
# shellcheck disable=SC2016 # the shim expands $PPID, not this shell
c100_cut='kill -9 $PPID; exit 0'
enum_case "--check: the counting shim alone changes nothing (control)" 0 "sub — isolated" 99 "$c100_lost" --check
enum_case "--all: the counting shim alone changes nothing (control)" 0 "sub — isolated" 99 "$c100_lost" --all
enum_case "--check: a list read that returns nothing, silently" 2 \
  "cannot list the submodules to check (the read above failed) — nothing was concluded" 2 "$c100_lost" --check
enum_case "--check: a list read that returns nothing names what it read" 2 \
  "git config exited 0 with 0 path(s) read) — nothing was concluded" 2 "$c100_lost" --check
enum_case "--check: a list read git fails reports git's error" \
  2 "fatal: injected .gitmodules read failure" 2 "$c100_fatal" --check
enum_case "--check: a list read that matches nothing beside a recorded gitlink" 2 \
  "git config exited 1 with 0 path(s) read, yet the index records a submodule" 2 "$c100_no_match" --check
enum_case "--all: a list read that returns nothing, silently" 2 \
  "cannot list the submodules to initialise (the read above failed) — none was initialised" 2 "$c100_lost" --all
enum_case "--all: a list read git fails names its status" \
  2 "git config exited 128 with 0 path(s) read" 2 "$c100_fatal" --all
enum_case "--check: a list read cut before git's exit status" 2 \
  "the read ended before git's exit status arrived" 2 "$c100_cut" --check
enum_case "--all: a list read cut before git's exit status" 2 \
  "the read ended before git's exit status arrived" 2 "$c100_cut" --all
# A list that is empty because nothing is registered is still a clean result for both modes.
exit_case "--all: a repository that never had a .gitmodules (#5392)" 0 "$c72" --all

# 102. monorepo#5392, the origin check: `origin_is_own` reads `.gitmodules` again for the section key of
# the path it checks. Through an unchecked process substitution a lost read left no key, which reads as
# "no URL registered": a finding (exit 1) where nothing was concluded. It must be UNKNOWN (exit 2). The
# shim also counts reads made with `git -C <dir>`, the form the old check used, so these cases fail
# against it. Every caller names a path it found in `.gitmodules`, so a read listing nothing is lost too.
c102_n=0
# c102_case <name> <want rc> <text> <which enumeration fails> <what git does instead> <args...>
c102_case() {
  local name=$1 want=$2 text=$3 nth=$4 body=$5 dir
  shift 5
  c102_n=$((c102_n + 1))
  dir="$tmp/c102-$c102_n-shim"
  mkdir -p "$dir"
  cat >"$dir/git" <<EOF
#!/usr/bin/env bash
a=("\$@")
[[ "\${a[0]:-}" == -C ]] && a=("\${a[@]:2}")
if [[ "\${a[0]:-} \${a[1]:-} \${a[2]:-} \${a[3]:-} \${a[4]:-}" == "config -z -f .gitmodules --get-regexp" ]]; then
  n=\$(( \$(cat "$dir/count" 2>/dev/null || echo 0) + 1 ))
  echo "\$n" >"$dir/count"
  if [[ \$n -eq $nth ]]; then $body; fi
fi
exec "$c100_git" "\$@"
EOF
  chmod +x "$dir/git"
  probe_run "$dir" "$c100/super" "$@"
  report "#5392 origin: $name exits $want" \
    "$([[ $rc -eq $want ]] && grep -qF -- "$text" <<<"$out" && echo yes || echo no)" "rc=$rc $out"
}
c102_unknown="sub — UNKNOWN: could not read which repository .gitmodules registers for it"
c102_case "--check: the counting shim alone changes nothing (control)" 0 "sub — isolated" 99 "$c100_lost" --check
# --check: the startup check (1st), the list (2nd), the probe's registration read (3rd), then the origin
# check (4th). --advance reads the name to look for an unfinished run (3rd) before its origin check (4th), and
# repair reads the name to lock first.
c102_case "--check: an origin read that returns nothing, silently" 2 \
  "$c102_unknown (git config exited 0 with 0 path(s)" 4 "$c100_lost" --check
c102_case "--check: an origin read git fails reports git's error" \
  2 "fatal: injected .gitmodules read failure" 4 "$c100_fatal" --check
c102_case "--check: an origin read git fails names its status" \
  2 "$c102_unknown (git config exited 128" 4 "$c100_fatal" --check
c102_case "--check: an origin read that matches nothing" \
  2 "$c102_unknown (git config exited 1 with 0 path(s)" 4 "$c100_no_match" --check
c102_case "--check: an origin read cut before git's exit status" 2 \
  "$c102_unknown (the read ended before git's exit status arrived" 4 "$c100_cut" --check
c102_case "init: the read for the lock that returns nothing" \
  2 "could not tell which module directory 'sub' uses" 3 "$c100_lost" sub
c102_case "init: repair's origin read that returns nothing" 2 "$c102_unknown" 4 "$c100_lost" sub
c102_case "--advance: the read for the unfinished run that returns nothing" \
  2 "could not tell which module directory 'sub' uses" 3 "$c100_lost" --advance sub
c102_case "--advance: the origin read that returns nothing" 2 "$c102_unknown" 4 "$c100_lost" --advance sub

# 103. A submodule that MOVED (same name, new path) reuses its module directory, whose config.worktree still
# names the old path. Git then checked the files out into the OLD folder and left the new one empty
# (monorepo#5575). The new path must be populated, the old folder left alone, and a linked worktree must
# resolve to itself at every point, including while git populates: the shim records that from inside
# `git submodule update`, straight after git has written its shared core.worktree.
c103_mark="submodule-init/sub/state.unfinished"
# What `git status` lists with the options given here, or a line that says it failed.
changes_in() { git "$@" status --porcelain || echo "git status failed"; }
# As a run that started where the submodule stands now, and then was stopped.
mark_unfinished() {
  local module=(-C "$1/.git/modules/sub" --git-dir=. --work-tree=.) ref commit log
  mkdir -p "$1/.git/${c103_mark%/*}"
  commit="$(git "${module[@]}" rev-parse HEAD)"
  log="$(git "${module[@]}" reflog -2 --no-show-signature --date=unix --format='%H %gd %gs' HEAD -- | cksum | tr ' ' -)"
  ref="$(git "${module[@]}" symbolic-ref -q HEAD)" || ref=''
  if [ -n "$ref" ]; then
    echo "branch $ref $commit $log"
  else
    echo "detached $commit $log"
  fi >"$1/.git/$c103_mark"
}
mk_moved() {
  local to=${2:-moved/sub}
  mk_super "$1"
  (cd "$1/super" && "$helper" sub >/dev/null 2>&1)
  git -C "$1/super/sub" worktree add -q -b live "$1/live"
  rm -f "$1/super/.git/modules/sub/worktrees/live/config.worktree"
  (
    cd "$1/super"
    pin=$(git rev-parse :sub)
    git config -f .gitmodules submodule.sub.path "$to"
    git update-index --force-remove sub
    git update-index --add --cacheinfo "160000,$pin,$to"
    git add .gitmodules
    git commit -q -m "move sub"
  )
}
c103="$tmp/c103"
mk_moved "$c103"
echo "old folder" >"$c103/super/sub/untracked.txt"
c103_git="$(command -v git)"
mkdir -p "$c103/shim"
cat >"$c103/shim/git" <<SHIM
#!/usr/bin/env bash
"$c103_git" "\$@"
rc=\$?
if [ "\${1:-} \${2:-}" = "submodule update" ]; then
  "$c103_git" -C "$c103/live" rev-parse --show-toplevel >"$c103/during" 2>&1
fi
exit \$rc
SHIM
chmod +x "$c103/shim/git"
out="$(cd "$c103/super" && PATH="$c103/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: the new path is populated and isolated" \
  "$([[ $rc -eq 0 && -f "$c103/super/moved/sub/file.txt" && "$out" == *"moved/sub — isolated"* ]] &&
    echo yes || echo no)" "rc=$rc $out"
report "moved: a finished move leaves no unfinished marker" \
  "$([[ ! -e "$c103/super/.git/$c103_mark" ]] && echo yes || echo no)"
report "moved: the new path resolves to itself" \
  "$([[ "$(git -C "$c103/super/moved/sub" rev-parse --show-toplevel)" == "$(real_dir "$c103/super/moved/sub")" ]] &&
    echo yes || echo no)"
report "moved: the old folder keeps its files" \
  "$([[ -f "$c103/super/sub/file.txt" && -f "$c103/super/sub/untracked.txt" ]] && echo yes || echo no)"
report "moved: a linked worktree resolves to itself while git populates" \
  "$([[ "$(cat "$c103/during")" == "$(real_dir "$c103/live")" ]] && echo yes || echo no)" "$(cat "$c103/during")"
report "moved: a linked worktree keeps its branch and stays clean" \
  "$([[ "$(git -C "$c103/live" branch --show-current)" == live && -z "$(changes_in -C "$c103/live")" ]] &&
    echo yes || echo no)"

# 103b. The old checkout shares its index with the new one, so uncommitted work there is refused, untouched.
c103b="$tmp/c103b"
mk_moved "$c103b"
echo staged >"$c103b/super/sub/file.txt"
git -C "$c103b/super/sub" add file.txt
out="$(cd "$c103b/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: uncommitted changes in the old folder are refused (exit 1) and stay staged" \
  "$([[ $rc -eq 1 && "$out" == *"uncommitted changes"* && ! -e "$c103b/super/moved/sub/.git" &&
    "$(git -C "$c103b/super/sub" diff --cached --name-only)" == file.txt ]] && echo yes || echo no)" "rc=$rc $out"

# 103c. A pinned commit that cannot be fetched stops the move before anything changes.
c103c="$tmp/c103c"
mk_moved "$c103c"
(cd "$c103c/super" && git update-index --cacheinfo 160000,1111111111111111111111111111111111111111,moved/sub)
out="$(cd "$c103c/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a pin that cannot be fetched exits UNKNOWN (2) and leaves the old checkout working and clean" \
  "$([[ $rc -eq 2 && "$(git -C "$c103c/super/sub" rev-parse --show-toplevel)" == "$(real_dir "$c103c/super/sub")" &&
  -z "$(changes_in -C "$c103c/super/sub")" ]] && echo yes || echo no)" "rc=$rc $out"
(cd "$c103c/super" && git update-index --cacheinfo "160000,$(git rev-parse HEAD:moved/sub),moved/sub")
out="$(cd "$c103c/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a re-run with a good pin completes the move" \
  "$([[ $rc -eq 0 && -f "$c103c/super/moved/sub/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# 103d. With the old folder already gone, the recorded path dangles; the new path is still populated.
c103d="$tmp/c103d"
mk_moved "$c103d"
rm -rf "$c103d/super/sub"
out="$(cd "$c103d/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a missing old folder does not block the new one" \
  "$([[ $rc -eq 0 && -f "$c103d/super/moved/sub/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# 103e. A populate that fails AFTER git moved the shared HEAD and index must not aim them back at the old
# folder, whose files no longer match. The new path stays recorded and a re-run completes the move.
c103e="$tmp/c103e"
mk_moved "$c103e"
(
  cd "$c103e/remote-sub"
  echo second >file.txt
  git commit -q -am second
)
git -C "$c103e/super/sub" fetch -q
(cd "$c103e/super" && git update-index --cacheinfo "160000,$(git -C ../remote-sub rev-parse HEAD),moved/sub")
printf '#!/bin/sh\nexit 1\n' >"$c103e/super/.git/modules/sub/hooks/post-checkout"
chmod +x "$c103e/super/.git/modules/sub/hooks/post-checkout"
out="$(cd "$c103e/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a populate that fails after the checkout exits UNKNOWN (2) and asks for a re-run" \
  "$([[ $rc -eq 2 && "$out" == *"to finish"* ]] && echo yes || echo no)" "rc=$rc $out"
report "moved: that failure leaves files, HEAD and index in agreement" \
  "$([[ "$(cat "$c103e/super/moved/sub/file.txt")" == second && -z "$(changes_in -C "$c103e/super/moved/sub")" ]] &&
    echo yes || echo no)"
rm "$c103e/super/.git/modules/sub/hooks/post-checkout"
out="$(cd "$c103e/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: the re-run finishes the move" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"

# 103f. A run killed after the new path was recorded and before git populated it: a re-run completes.
c103f="$tmp/c103f"
mk_moved "$c103f"
git config -f "$c103f/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103f/super")/moved/sub"
out="$(cd "$c103f/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a re-run completes an interrupted move" \
  "$([[ $rc -eq 0 && -f "$c103f/super/moved/sub/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# Work staged in the shared index between those runs is refused, and the advised command saves it although
# the new folder does not exist.
c103f="$tmp/c103f2"
mk_moved "$c103f"
c103f_git_dir="$c103f/super/.git/modules/sub"
git -C "$c103f/super/sub" checkout -q -b work
echo staged >"$c103f/super/sub/file.txt"
git -C "$c103f/super/sub" add file.txt
git config -f "$c103f_git_dir/config.worktree" core.worktree "$(real_dir "$c103f/super")/moved/sub"
out="$(cd "$c103f/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a re-run refuses staged work (exit 1) and keeps it" \
  "$([[ $rc -eq 1 && "$out" == *"(staged)"* && ! -e "$c103f/super/moved/sub/.git" &&
    "$(git --git-dir="$c103f_git_dir" --work-tree="$c103f" show :file.txt)" == staged ]] &&
    echo yes || echo no)" "rc=$rc $out"
c103f_fix="$(sed -n "s/.*commit them with '\(.*\)' (on a branch.*/\1/p" <<<"$out")"
c103f_fixed="$(cd "$c103f/super" && bash -c "${c103f_fix:-false} -q -m saved" 2>&1)" && rc=0 || rc=$?
out="$(cd "$c103f/super" && "$helper" moved/sub 2>&1)" || rc=$?
report "moved: the advised commit saves that work and the next run completes" \
  "$([[ $rc -eq 0 && -f "$c103f/super/moved/sub/file.txt" &&
    "$(git -C "$c103f/super/moved/sub" show work:file.txt)" == staged ]] && echo yes || echo no)" \
  "rc=$rc $c103f_fix: $c103f_fixed $out"

# A path that cannot be recorded is UNKNOWN, not git's own status, also for a linked worktree.
for c103f_lock in config.worktree worktrees/live/config.worktree; do
  c103f="$tmp/c103f-${c103f_lock%%/*}"
  mk_moved "$c103f"
  : >"$c103f/super/.git/modules/sub/$c103f_lock.lock"
  out="$(cd "$c103f/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  report "moved: a locked $c103f_lock exits UNKNOWN (2), not populated" \
    "$([[ $rc -eq 2 && "$out" == *"could not record the new path"* && ! -e "$c103f/super/moved/sub/.git" ]] &&
      echo yes || echo no)" "rc=$rc $out"
done

# 103g. An edit hidden by assume-unchanged is invisible to `git status`; the move is refused, not waved on.
c103g="$tmp/c103g"
mk_moved "$c103g"
git -C "$c103g/super/sub" update-index --assume-unchanged file.txt
echo hidden >"$c103g/super/sub/file.txt"
out="$(cd "$c103g/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: an edit hidden by index flags is refused (exit 1), nothing changed" \
  "$([[ $rc -eq 1 && "$out" == *"can hide changes"* && ! -e "$c103g/super/moved/sub/.git" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# 103h. An old folder whose repository cannot be read is unexamined, never "someone else's": UNKNOWN.
c103h="$tmp/c103h"
mk_moved "$c103h"
echo "gitdir: $c103h/nowhere" >"$c103h/super/sub/.git"
out="$(cd "$c103h/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: an old folder that cannot be read exits UNKNOWN (2), nothing changed" \
  "$([[ $rc -eq 2 && "$out" == *"nothing was changed"* && ! -e "$c103h/super/moved/sub/.git" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# 103i. An old folder under a parent that cannot be searched looks missing to `[ -e ]`. It may hold staged
# work, so it is UNKNOWN, not gone. Root can search anything, so this proves nothing there.
if [ "$(id -u)" -ne 0 ]; then
  c103i="$tmp/c103i"
  mk_moved "$c103i"
  mkdir "$c103i/vault"
  mv "$c103i/super/sub" "$c103i/vault/sub"
  echo "gitdir: $(real_dir "$c103i/super")/.git/modules/sub" >"$c103i/vault/sub/.git"
  git config -f "$c103i/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103i/vault/sub")"
  echo staged >"$c103i/vault/sub/file.txt"
  git -C "$c103i/vault/sub" add file.txt
  chmod 000 "$c103i/vault"
  out="$(cd "$c103i/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  chmod 700 "$c103i/vault"
  report "moved: an old folder that cannot be reached exits UNKNOWN (2) and keeps its staged work" \
    "$([[ $rc -eq 2 && "$out" == *"still exists"* &&
      "$(git -C "$c103i/vault/sub" diff --cached --name-only)" == file.txt ]] && echo yes || echo no)" "rc=$rc $out"
fi

# 103j. There is no undo: a populate that fails after the new path is recorded, before git checks anything
# out, must leave a folder the re-run fills rather than one it takes for populated.
c103j="$tmp/c103j"
mk_moved "$c103j"
mkdir -p "$c103j/shim"
cat >"$c103j/shim/git" <<SHIM
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "submodule update" ]; then
  mkdir -p "$c103j/super/moved/sub"
  echo "gitdir: ../../.git/modules/sub" >"$c103j/super/moved/sub/.git"
  rm -f "$c103j/super/.git/modules/sub/index"
  exit 1
fi
exec "$c103_git" "\$@"
SHIM
chmod +x "$c103j/shim/git"
out="$(cd "$c103j/super" && PATH="$c103j/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a populate that fails before the checkout exits UNKNOWN (2) and asks for a re-run" \
  "$([[ $rc -eq 2 && "$out" == *"to finish"* ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c103j/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a re-run after that failure completes the move" \
  "$([[ $rc -eq 0 && -f "$c103j/super/moved/sub/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# 103k. The index at stake is the module directory's own. When the recorded path names a clean linked
# worktree instead of the old checkout, staged work in that index must still be refused.
c103k="$tmp/c103k"
mk_moved "$c103k"
echo staged >"$c103k/super/sub/file.txt"
git -C "$c103k/super/sub" add file.txt
git config -f "$c103k/super/.git/modules/sub/worktrees/live/config.worktree" core.worktree "$(real_dir "$c103k/live")"
git config -f "$c103k/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103k/live")"
out="$(cd "$c103k/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: staged work is refused even when the recorded path is another worktree" \
  "$([[ $rc -eq 1 && "$out" == *"(staged)"* && ! -e "$c103k/super/moved/sub/.git" ]] && echo yes || echo no)" \
  "rc=$rc $out"
report "moved: that refusal keeps the staged work" \
  "$([[ "$(git -C "$c103k/super/.git/modules/sub" --git-dir=. --work-tree=. \
    diff-index --cached --name-only HEAD --)" == file.txt ]] &&
    echo yes || echo no)"

# 103l. Linked worktrees that cannot be listed cannot be pinned, so the shared path must not change.
if [ "$(id -u)" -ne 0 ]; then
  c103l="$tmp/c103l"
  mk_moved "$c103l"
  c103l_git_dir="$c103l/super/.git/modules/sub"
  for c103l_dir in "$c103l_git_dir/worktrees" "$c103l_git_dir/worktrees/live"; do
    chmod 000 "$c103l_dir"
    out="$(cd "$c103l/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
    chmod 700 "$c103l_dir"
    report "moved: unreadable ${c103l_dir##*/} exits UNKNOWN (2), nothing changed" \
      "$([[ $rc -eq 2 && "$out" == *"every linked worktree"* && ! -e "$c103l/super/moved/sub/.git" &&
        "$(git -C "$c103l/super/sub" rev-parse --show-toplevel)" == "$(real_dir "$c103l/super/sub")" ]] &&
        echo yes || echo no)" "rc=$rc $out"
  done

fi

# An empty record of where a linked worktree lives cannot be pinned either.
c103l="$tmp/c103l2"
mk_moved "$c103l"
: >"$c103l/super/.git/modules/sub/worktrees/live/gitdir"
cp "$c103l/super/.git/modules/sub/config.worktree" "$c103l/before"
out="$(cd "$c103l/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: an empty linked worktree record exits UNKNOWN (2), nothing changed" \
  "$([[ $rc -eq 2 && "$out" == *"nothing was changed"* &&
    ! -e "$c103l/super/.git/modules/sub/worktrees/live/config.worktree" ]] &&
    cmp -s "$c103l/before" "$c103l/super/.git/modules/sub/config.worktree" && echo yes || echo no)" "rc=$rc $out"

# A populated folder refuses that record too, before its shared configuration is rewritten.
c103l="$tmp/c103l3"
mk_moved "$c103l"
(cd "$c103l/super" && "$helper" moved/sub >/dev/null 2>&1)
git config -f "$c103l/super/.git/modules/sub/config" core.worktree "$c103l/live"
: >"$c103l/super/.git/modules/sub/worktrees/live/gitdir"
cp "$c103l/super/.git/modules/sub/config" "$c103l/before"
out="$(cd "$c103l/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "repair: an empty linked worktree record exits UNKNOWN (2), nothing changed" \
  "$([[ $rc -eq 2 && "$out" == *"nothing was changed"* ]] &&
    cmp -s "$c103l/before" "$c103l/super/.git/modules/sub/config" && echo yes || echo no)" "rc=$rc $out"

# 103m. The same as 103i, reached through a link whose target cannot be examined.
if [ "$(id -u)" -ne 0 ]; then
  c103m="$tmp/c103m"
  mk_moved "$c103m"
  mkdir -p "$c103m/vault/parent"
  mv "$c103m/super/sub" "$c103m/vault/parent/sub"
  ln -s "$(real_dir "$c103m/vault")/parent" "$c103m/link"
  echo "gitdir: $(real_dir "$c103m/super")/.git/modules/sub" >"$c103m/vault/parent/sub/.git"
  git config -f "$c103m/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103m")/link/sub"
  echo staged >"$c103m/vault/parent/sub/file.txt"
  git -C "$c103m/vault/parent/sub" add file.txt
  chmod 000 "$c103m/vault"
  out="$(cd "$c103m/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  chmod 700 "$c103m/vault"
  report "moved: an old folder behind an unreadable link exits UNKNOWN (2) and keeps its staged work" \
    "$([[ $rc -eq 2 && "$out" == *"still exists"* &&
      "$(git -C "$c103m/vault/parent/sub" diff --cached --name-only)" == file.txt ]] &&
      echo yes || echo no)" "rc=$rc $out"
fi

# 103n. A pinned commit the module directory lacks is fetched before anything changes, also when the
# recorded old folder is gone.
c103n="$tmp/c103n"
mk_moved "$c103n"
rm -rf "$c103n/super/sub"
(
  cd "$c103n/remote-sub"
  echo second >file.txt
  git commit -q -am second
)
(cd "$c103n/super" && git update-index --cacheinfo "160000,$(git -C ../remote-sub rev-parse HEAD),moved/sub")
out="$(cd "$c103n/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a pinned commit not fetched yet is fetched and checked out" \
  "$([[ $rc -eq 0 && "$(cat "$c103n/super/moved/sub/file.txt" 2>/dev/null)" == second ]] && echo yes || echo no)" \
  "rc=$rc $out"

# 103o. An old path that differs from the new one only by a trailing newline is still a move.
c103o="$tmp/c103o"
mk_moved "$c103o"
mkdir -p "$c103o/super/moved"
mv "$c103o/super/sub" "$c103o/super/moved/sub"$'\n'
echo "gitdir: $(real_dir "$c103o/super")/.git/modules/sub" >"$c103o/super/moved/sub"$'\n'"/.git"
git config -f "$c103o/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103o/super")/moved/sub"$'\n'
echo staged >"$c103o/super/moved/sub"$'\n'"/file.txt"
git -C "$c103o/super/moved/sub"$'\n' add file.txt
out="$(cd "$c103o/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: staged work is refused when the old path only adds a trailing newline" \
  "$([[ $rc -eq 1 && "$out" == *"uncommitted changes"* &&
    "$(git -C "$c103o/super/.git/modules/sub" --git-dir=. --work-tree=. \
      diff-index --cached --name-only HEAD --)" == file.txt ]] &&
    echo yes || echo no)" "rc=$rc $out"

# 103p. A run killed after git wrote the link and dropped the index, before any file: the folder is not
# "populated with nothing missing". With some files already there, what is missing cannot be told. The path
# has a space. The module's own HEAD is not the pin, and a branch with the pin's hash as its name points there
# too, so the run must check out the pinned commit itself.
c103p="$tmp/c103p"
mk_moved "$c103p" "moved/my sub"
c103p_git_dir="$(real_dir "$c103p/super")/.git/modules/sub"
c103p_pin="$(git -C "$c103p/super" rev-parse ":0:moved/my sub")"
c103p_pinned="$(git -C "$c103p/super/sub" show "$c103p_pin:file.txt")"
echo "not pinned" >"$c103p/super/sub/file.txt"
git -C "$c103p/super/sub" commit -q -a -m "not pinned"
git -C "$c103p/super/sub" update-ref "refs/heads/$c103p_pin" HEAD
git config -f "$c103p_git_dir/config.worktree" core.worktree "$(real_dir "$c103p/super")/moved/my sub"
mkdir -p "$c103p/super/moved/my sub"
echo "gitdir: $c103p_git_dir" >"$c103p/super/moved/my sub/.git"
rm -f "$c103p_git_dir/index"
echo partial >"$c103p/super/moved/my sub/file.txt"
mark_unfinished "$c103p/super"
out="$(cd "$c103p/super" && "$helper" "moved/my sub" 2>&1)" && rc=0 || rc=$?
report "moved: finishing a partial checkout without an index refuses to overwrite a file and names it" \
  "$([[ $rc -eq 1 && "$out" == *file.txt*"nothing was overwritten"* &&
    "$(cat "$c103p/super/moved/my sub/file.txt")" == partial ]] && echo yes || echo no)" "rc=$rc $out"
# Not even an ignored one. Once that file is moved away only the link is left, and git itself takes the branch.
# The run after that completes the checkout, with the pinned files even where a replacement for the pin exists.
echo file.txt >>"$c103p_git_dir/info/exclude"
out="$(cd "$c103p/super" && "$helper" "moved/my sub" 2>&1)" && rc=0 || rc=$?
report "moved: finishing it refuses to overwrite an ignored file too" \
  "$([[ $rc -eq 1 && "$out" == *file.txt*"nothing was overwritten"* &&
    "$(cat "$c103p/super/moved/my sub/file.txt")" == partial ]] && echo yes || echo no)" "rc=$rc $out"
c103p_other="$(git --git-dir="$c103p_git_dir" --work-tree="$c103p" commit-tree -m other \
  "$(git --git-dir="$c103p_git_dir" --work-tree="$c103p" mktree </dev/null)")"
git --git-dir="$c103p_git_dir" --work-tree="$c103p" replace "$c103p_pin" "$c103p_other"
mv "$c103p/super/moved/my sub/file.txt" "$c103p/kept.txt"
out="$(cd "$c103p/super" && "$helper" "moved/my sub" 2>&1)" && rc=0 || rc=$?
report "moved: git taking a branch named like the pinned commit is refused (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"not at its pinned commit $c103p_pin"* ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c103p/super" && "$helper" "moved/my sub" 2>&1)" && rc=0 || rc=$?
report "moved: once that file is moved away, a re-run completes" \
  "$([[ $rc -eq 0 && "$(cat "$c103p/super/moved/my sub/file.txt")" == "$c103p_pinned" &&
  -z "$(changes_in --no-replace-objects -C "$c103p/super/moved/my sub")" ]] && echo yes || echo no)" \
  "rc=$rc $out"
rm -f "$c103p/super/moved/my sub/file.txt" "$c103p_git_dir/index"
# Without the branch named like the pinned commit, which 103t covers for this.
git --git-dir="$c103p_git_dir" update-ref -d "refs/heads/$c103p_pin"
out="$(cd "$c103p/super" && "$helper" "moved/my sub" 2>&1)" && rc=0 || rc=$?
report "moved: a folder holding only the git link is populated by the re-run" \
  "$([[ $rc -eq 0 && "$(git -C "$c103p/super/moved/my sub" rev-parse HEAD)" == "$c103p_pin" &&
  -z "$(changes_in --no-replace-objects -C "$c103p/super/moved/my sub")" ]] && echo yes || echo no)" "rc=$rc $out"

# 103q. A module directory of another repository is refused before its configuration is rewritten.
c103q="$tmp/c103q"
mk_moved "$c103q"
git -C "$c103q/super/sub" remote set-url origin "$c103q/elsewhere"
cp "$c103q/super/.git/modules/sub/config.worktree" "$c103q/before"
out="$(cd "$c103q/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: another repository's module directory is refused (exit 1), nothing changed" \
  "$([[ $rc -eq 1 && "$out" != *"submodule sync"* && ! -e "$c103q/super/moved/sub/.git" &&
    ! -e "$c103q/super/.git/modules/sub/worktrees/live/config.worktree" ]] &&
    cmp -s "$c103q/before" "$c103q/super/.git/modules/sub/config.worktree" && echo yes || echo no)" "rc=$rc $out"

# The advised command for a renamed repository runs although the new folder does not exist yet.
c103q_fix="$(sed -n "s/.*set its new URL with '\(.*\)' and re-run.*/\1/p" <<<"$out")"
c103q_url="$(git config -f "$c103q/super/.gitmodules" submodule.sub.url)"
printf -v c103q_url_quoted '%q' "$c103q_url"
c103q_git_dir="$c103q/super/.git/modules/sub"
git config -f "$c103q_git_dir/config.worktree" core.worktree "$(real_dir "$c103q/super")/moved/sub"
c103q_fixed="$(cd "$c103q/super" && bash -c "${c103q_fix/<url>/$c103q_url_quoted}" 2>&1)" && rc=0 || rc=$?
report "moved: the advised URL change works before the new folder exists" \
  "$([[ -n "$c103q_fix" && $rc -eq 0 &&
    "$(git config -f "$c103q_git_dir/config" remote.origin.url)" == "$c103q_url" ]] &&
    echo yes || echo no)" \
  "rc=$rc $c103q_fix: $c103q_fixed"
git config -f "$c103q_git_dir/config" remote.origin.url "$c103q/elsewhere"

# The same when the new path is already recorded, as on a re-run, and when none is recorded.
for c103q_case in recorded unrecorded; do
  if [ "$c103q_case" = recorded ]; then
    git config -f "$c103q_git_dir/config.worktree" core.worktree "$(real_dir "$c103q/super")/moved/sub"
  else
    git config -f "$c103q_git_dir/config.worktree" --unset core.worktree
  fi
  cp "$c103q_git_dir/config.worktree" "$c103q/before"
  out="$(cd "$c103q/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  report "moved: another repository's module directory is refused with the new path $c103q_case" \
    "$([[ $rc -eq 1 && ! -e "$c103q/super/moved/sub/.git" && ! -e "$c103q_git_dir/worktrees/live/config.worktree" ]] &&
      cmp -s "$c103q/before" "$c103q_git_dir/config.worktree" && echo yes || echo no)" "rc=$rc $out"
done

# Nor is the link of an interrupted populate removed: git commands there would act on the superproject.
git config -f "$c103q_git_dir/config.worktree" core.worktree "$(real_dir "$c103q/super")/moved/sub"
mkdir -p "$c103q/super/moved/sub"
echo "gitdir: $(real_dir "$c103q/super")/.git/modules/sub" >"$c103q/super/moved/sub/.git"
mv "$c103q_git_dir/index" "$c103q/index"
out="$(cd "$c103q/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a refused folder keeps its git link" \
  "$([[ $rc -eq 1 && "$out" == *"WRONG REPOSITORY"* && -f "$c103q/super/moved/sub/.git" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# 103r. A new path that reads like an index stage (`1:sub`), and a pin only the tracking remote can supply,
# on a branch that shares its name with a tag.
c103r="$tmp/c103r"
mk_moved "$c103r"
git clone -q "$c103r/remote-sub" "$c103r/upstream"
(
  cd "$c103r/upstream"
  echo second >file.txt
  git commit -q -am second
)
c103r_branch="$(git -C "$c103r/upstream" branch --show-current)"
(
  cd "$c103r/super/sub"
  git checkout -q -B "$c103r_branch"
  git remote add upstream "$c103r/upstream"
  git config "branch.$c103r_branch.remote" upstream
  git tag "$c103r_branch"
)
(
  cd "$c103r/super"
  git config -f .gitmodules submodule.sub.path 1:sub
  git update-index --force-remove moved/sub
  git update-index --add --cacheinfo "160000,$(git -C ../upstream rev-parse HEAD),1:sub"
)
out="$(cd "$c103r/super" && "$helper" 1:sub 2>&1)" && rc=0 || rc=$?
report "moved: the pin of a stage-like path is read and fetched from the tracking remote" \
  "$([[ $rc -eq 0 && "$(cat "$c103r/super/1:sub/file.txt" 2>/dev/null)" == second ]] && echo yes || echo no)" \
  "rc=$rc $out"

# 103s. A linked worktree whose folder name ends in a newline, beside one without it: the move pins the
# right folder, and a worktree that resolves to its neighbour is reported.
c103s="$tmp/c103s"
mk_moved "$c103s"
c103s_live="$(real_dir "$c103s")/live"$'\n'
mv "$c103s/live" "$c103s_live"
printf '%s/.git\n' "$c103s_live" >"$c103s/super/.git/modules/sub/worktrees/live/gitdir"
mkdir "$c103s/live"
out="$(cd "$c103s/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
c103s_got="$(git config -z -f "$c103s/super/.git/modules/sub/worktrees/live/config.worktree" core.worktree | tr '\0' x)"
report "moved: a linked worktree whose folder name ends in a newline keeps its own path" \
  "$([[ $rc -eq 0 && "$c103s_got" == "${c103s_live}x" ]] && echo yes || echo no)" "rc=$rc $c103s_got $out"
git config -f "$c103s/super/.git/modules/sub/worktrees/live/config.worktree" core.worktree "$(real_dir "$c103s")/live"
out="$(cd "$c103s/super" && "$helper" --check moved/sub 2>&1)" && rc=0 || rc=$?
report "check: a linked worktree that resolves to a folder without its trailing newline is refused (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"ISOLATION BROKEN"* ]] && echo yes || echo no)" "rc=$rc $out"

# Pin the moved submodule of $1 to a newer commit than the one its old folder has.
pin_newer() {
  (cd "$1/remote-sub" && echo newer >file.txt && git commit -q -a -m newer)
  (cd "$1/super" && git update-index --cacheinfo "160000,$(git -C "$1/remote-sub" rev-parse HEAD),${2:-moved/sub}")
}
# The command that $2 introduces and $3 follows in the message $1.
advised() { sed -n "s/.*$2 '\(.*\)'$3.*/\1/p" <<<"$1"; }

# 103t. Git writes the index before HEAD. A run stopped between the two has every file, but is not done.
c103t="$tmp/c103t"
mk_moved "$c103t"
pin_newer "$c103t"
c103t_git_dir="$c103t/super/.git/modules/sub"
: >"$c103t_git_dir/HEAD.lock"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
rm -f "$c103t_git_dir/HEAD.lock"
report "moved: a populate that cannot write HEAD exits UNKNOWN (2)" \
  "$([[ $rc -eq 2 ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a re-run finishes the pinned files on the old commit at the pin" \
  "$([[ $rc -eq 0 &&
    "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$(git -C "$c103t/super" rev-parse :moved/sub)" &&
    -z "$(changes_in -C "$c103t/super/moved/sub")" ]] && echo yes || echo no)" "rc=$rc $out"

# The same state with a detached commit that no branch names: that commit must be kept first.
c103t="$tmp/c103t2"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
c103t_pin="$(git -C "$c103t/super" rev-parse :moved/sub)"
echo mine >"$c103t/super/moved/sub/file.txt"
git -C "$c103t/super/moved/sub" checkout -q --detach
git -C "$c103t/super/moved/sub" commit -q -a -m mine
c103t_mine="$(git -C "$c103t/super/moved/sub" rev-parse HEAD)"
git -C "$c103t/super/moved/sub" checkout -q "$c103t_pin" -- file.txt
mark_unfinished "$c103t/super"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
c103t_fix="$(advised "$out" "keep them with" ", then re-run")"
report "moved: commits on no branch are kept before the pinned commit is checked out" \
  "$([[ $rc -eq 1 && "$out" == *"1 commit(s) on no branch"* &&
    "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_mine" ]] && echo yes || echo no)" "rc=$rc $out"
c103t_fixed="$(cd "$c103t/super" && bash -c "${c103t_fix:-false}" 2>&1)" && rc=0 || rc=$?
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" || rc=$?
report "moved: once a branch keeps them, the re-run finishes at the pinned commit" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_pin" &&
  -n "$(git -C "$c103t/super/moved/sub" for-each-ref --contains "$c103t_mine" refs/heads)" ]] &&
    echo yes || echo no)" \
  "rc=$rc $c103t_fix: $c103t_fixed $out"

# Nor may the advice for a missing index leave that commit unnamed.
c103t="$tmp/c103t3"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
git -C "$c103t/super/moved/sub" checkout -q --detach
echo mine >"$c103t/super/moved/sub/file.txt"
git -C "$c103t/super/moved/sub" commit -q -a -m mine
rm -f "$c103t/super/.git/modules/sub/index"
mark_unfinished "$c103t/super"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: commits on no branch are kept before a missing index is repaired" \
  "$([[ $rc -eq 1 && "$out" == *"1 commit(s) on no branch"* && "$out" != *"no index"* ]] && echo yes || echo no)" \
  "rc=$rc $out"

# Work staged while the pinned commit is being fetched is refused like any other.
c103t="$tmp/c103t4"
mk_moved "$c103t"
pin_newer "$c103t"
mkdir -p "$c103t/shim"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
"$c103_git" "\$@"
rc=\$?
case " \$* " in
*" fetch "*)
  echo staged >"$c103t/super/sub/file.txt"
  "$c103_git" -C "$c103t/super/sub" add file.txt
  ;;
esac
exit \$rc
SHIM
chmod +x "$c103t/shim/git"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: work staged during the fetch is refused (exit 1) and kept" \
  "$([[ $rc -eq 1 && "$out" == *"(staged)"* && "$(git -C "$c103t/super/sub" show :file.txt)" == staged ]] &&
    echo yes || echo no)" "rc=$rc $out"

# Nor may work staged after that check, while the new path is being recorded, be replaced.
c103t="$tmp/c103t5"
mk_moved "$c103t"
mkdir -p "$c103t/shim"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
"$c103_git" "\$@"
rc=\$?
case " \$* " in
*" core.worktree "*"/moved/sub ")
  echo staged >"$c103t/super/sub/file.txt"
  "$c103_git" --git-dir="$c103t/super/.git/modules/sub" --work-tree="$c103t/super/sub" add file.txt
  ;;
esac
exit \$rc
SHIM
chmod +x "$c103t/shim/git"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: work staged while the new path is recorded is refused (exit 1) and kept" \
  "$([[ $rc -eq 1 && "$out" == *"(staged)"* && "$out" == *"was not populated"* && ! -e "$c103t/super/moved/sub/.git" &&
    "$(git --git-dir="$c103t/super/.git/modules/sub" --work-tree="$c103t" show :file.txt)" == staged ]] &&
    echo yes || echo no)" "rc=$rc $out"

# A run stopped with only the link written still has the index of the old commit. Restoring that commit's files
# would finish at the wrong commit, so the folder is populated at the pinned one instead.
c103t="$tmp/c103t6"
mk_moved "$c103t"
pin_newer "$c103t"
git config -f "$c103t/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103t/super")/moved/sub"
mkdir -p "$c103t/super/moved/sub"
echo "gitdir: $(real_dir "$c103t/super")/.git/modules/sub" >"$c103t/super/moved/sub/.git"
mark_unfinished "$c103t/super"
c103t_pin="$(git -C "$c103t/super" rev-parse :moved/sub)"
c103t_old="$(git -C "$c103t/super/moved/sub" rev-parse HEAD)"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a folder with only its link and the old index is populated at the pinned commit" \
  "$([[ $rc -eq 0 && "$c103t_old" != "$c103t_pin" &&
    "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_pin" &&
    -f "$c103t/super/moved/sub/file.txt" && -z "$(changes_in -C "$c103t/super/moved/sub")" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# The same state without the marker is a checkout whose files were all deleted by hand: never move it.
git -C "$c103t/super/moved/sub" checkout -q -b mine "$c103t_old"
rm -f "$c103t/super/moved/sub/file.txt"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "a checkout whose files were all deleted by hand is refused (exit 1) and stays on its branch" \
  "$([[ $rc -eq 1 && "$out" == *"missing from its checkout"* &&
    "$(git -C "$c103t/super/moved/sub" branch --show-current)" == mine ]] && echo yes || echo no)" "rc=$rc $out"

# A commit without files leaves nothing to miss. The marker alone tells an ordinary checkout from a stopped run.
c103t="$tmp/c103t7"
mk_moved "$c103t"
git -C "$c103t/super/sub" checkout -q --orphan bare
git -C "$c103t/super/sub" rm -q -r -f .
git -C "$c103t/super/sub" commit -q --allow-empty -m "no files"
git config -f "$c103t/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103t/super")/moved/sub"
mkdir -p "$c103t/super/moved/sub"
echo "gitdir: $(real_dir "$c103t/super")/.git/modules/sub" >"$c103t/super/moved/sub/.git"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "a checkout of a commit without files stays on its branch" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/super/moved/sub" branch --show-current)" == bare ]] && echo yes || echo no)" \
  "rc=$rc $out"
mark_unfinished "$c103t/super"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a stopped run whose old commit has no files is populated at the pinned commit" \
  "$([[ $rc -eq 0 && -z "$(changes_in -C "$c103t/super/moved/sub")" &&
  "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$(git -C "$c103t/super" rev-parse :moved/sub)" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# A run stopped while git was writing files, before it wrote the index: nothing the old index lists is missing.
c103t="$tmp/c103t11"
mk_moved "$c103t"
echo "added by the pin" >"$c103t/remote-sub/added.txt"
git -C "$c103t/remote-sub" add added.txt
pin_newer "$c103t"
git -C "$c103t/super/sub" fetch -q origin
mark_unfinished "$c103t/super"
git config -f "$c103t/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103t/super")/moved/sub"
mkdir -p "$c103t/super/moved/sub"
echo "gitdir: $(real_dir "$c103t/super")/.git/modules/sub" >"$c103t/super/moved/sub/.git"
echo newer >"$c103t/super/moved/sub/file.txt"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a partial checkout with the old index is refused (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *file.txt*"not completely populated"* ]] && echo yes || echo no)" "rc=$rc $out"
mv "$c103t/super/moved/sub/file.txt" "$c103t/kept.txt"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: once the file in the way is moved, a re-run completes that one too" \
  "$([[ $rc -eq 0 && -f "$c103t/super/moved/sub/added.txt" && "$(cat "$c103t/super/moved/sub/file.txt")" == newer &&
  ! -e "$c103t/super/.git/$c103_mark" ]] && echo yes || echo no)" "rc=$rc $out"

# A file that the index hides is missing without `status` or a list of deleted files showing it.
mark_unfinished "$c103t/super"
git -C "$c103t/super/moved/sub" update-index --skip-worktree added.txt
rm -f "$c103t/super/moved/sub/added.txt"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a file hidden by skip-worktree keeps an unfinished run refused (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"hidden by skip-worktree"* && -e "$c103t/super/.git/$c103_mark" ]] &&
    echo yes || echo no)" "rc=$rc $out"
git -C "$c103t/super/moved/sub" update-index --no-skip-worktree added.txt
git -C "$c103t/super/moved/sub" checkout -q -- added.txt

# At the pinned commit with a file that differs, an unfinished run is still not done.
mark_unfinished "$c103t/super"
echo partial >"$c103t/super/moved/sub/file.txt"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a partly written file at the pinned commit is refused (exit 1) and kept" \
  "$([[ $rc -eq 1 && "$out" == *"some files differ"* && "$(cat "$c103t/super/moved/sub/file.txt")" == partial ]] &&
    echo yes || echo no)" "rc=$rc $out"

# A marker that cannot be written stops the move before anything changes.
c103t="$tmp/c103t12"
mk_moved "$c103t"
mkdir -p "$c103t/super/.git/$c103_mark"
cp "$c103t/super/.git/modules/sub/config.worktree" "$c103t/before"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: an unfinished marker that cannot be written exits UNKNOWN (2), nothing changed" \
  "$([[ $rc -eq 2 && "$out" == *"nothing was changed"* ]] &&
    cmp -s "$c103t/before" "$c103t/super/.git/modules/sub/config.worktree" && echo yes || echo no)" "rc=$rc $out"

# A refusal right before populating must leave the link: without it, git commands there act on the superproject.
c103t="$tmp/c103t8"
mk_moved "$c103t"
pin_newer "$c103t"
c103t_git_dir="$(real_dir "$c103t/super")/.git/modules/sub"
git config -f "$c103t_git_dir/config.worktree" core.worktree "$(real_dir "$c103t/super")/moved/sub"
mkdir -p "$c103t/super/moved/sub" "$c103t/shim"
echo "gitdir: $c103t_git_dir" >"$c103t/super/moved/sub/.git"
mark_unfinished "$c103t/super"
sed "s|/c103t5/|/c103t8/|g" "$tmp/c103t5/shim/git" >"$c103t/shim/git"
chmod +x "$c103t/shim/git"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a refusal right before populating keeps the folder's link" \
  "$([[ $rc -eq 1 && "$out" == *"was not populated"* &&
    "$(git -C "$c103t/super/moved/sub" rev-parse --absolute-git-dir)" == "$c103t_git_dir" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# A checkout at another commit with the same files is ordinary, unless a run did not finish.
c103t="$tmp/c103t9"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
c103t_old="$(git -C "$c103t/super/moved/sub" rev-parse HEAD)"
git -C "$c103t/remote-sub" commit -q --allow-empty -m "same files"
(cd "$c103t/super" && git update-index --cacheinfo "160000,$(git -C "$c103t/remote-sub" rev-parse HEAD),moved/sub")
git -C "$c103t/super/moved/sub" fetch -q origin
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "a checkout at another commit with the same files is left there" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_old" ]] && echo yes || echo no)" \
  "rc=$rc $out"
mark_unfinished "$c103t/super"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a stopped run at another commit with the same files is finished at the pin" \
  "$([[ $rc -eq 0 &&
    "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$(git -C "$c103t/super" rev-parse :moved/sub)" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# A first clone stopped between the index and HEAD has the pinned files at the remote's newest commit.
c103t="$tmp/c103t13"
mk_super "$c103t"
git clone -q "$c103t/super" "$c103t/fresh"
(cd "$c103t/remote-sub" && echo newest >file.txt && git commit -q -a -m newest)
mkdir -p "$c103t/shim"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
"$c103_git" "\$@" || exit
if [ "\${1:-} \${2:-}" = "submodule update" ]; then
  "$c103_git" -C "$c103t/remote-sub" rev-parse HEAD >"$c103t/fresh/.git/modules/sub/HEAD"
  exit 1
fi
SHIM
chmod +x "$c103t/shim/git"
out="$(cd "$c103t/fresh" && PATH="$c103t/shim:$PATH" "$helper" sub 2>&1)" && rc=0 || rc=$?
report "a first clone that stops partway exits UNKNOWN (2)" "$([[ $rc -eq 2 ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c103t/fresh" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "a re-run finishes that first clone at the pinned commit" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/fresh/sub" rev-parse HEAD)" == "$(git -C "$c103t/fresh" rev-parse :sub)" &&
  -z "$(changes_in -C "$c103t/fresh/sub")" ]] && echo yes || echo no)" "rc=$rc $out"

# A first clone that gets no repository leaves nothing to finish.
c103t="$tmp/c103t14"
mk_super "$c103t"
git clone -q "$c103t/super" "$c103t/fresh"
mv "$c103t/remote-sub" "$c103t/gone"
out="$(cd "$c103t/fresh" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "a first clone that cannot start leaves no unfinished marker" \
  "$([[ $rc -eq 2 && ! -e "$c103t/fresh/.git/$c103_mark" ]] && echo yes || echo no)" "rc=$rc $out"

# Two re-runs that find the same unfinished folder must not both act on it: the second would remove the link
# that the first has just finished with. The first is held right before git populates.
c103t="$tmp/c103t16"
mk_moved "$c103t"
git config -f "$c103t/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103t/super")/moved/sub"
mkdir -p "$c103t/super/moved/sub" "$c103t/shim"
echo "gitdir: $(real_dir "$c103t/super")/.git/modules/sub" >"$c103t/super/moved/sub/.git"
mark_unfinished "$c103t/super"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
root=\${0%/shim/git}
if [ "\${1:-} \${2:-}" = "submodule update" ]; then
  : >"\$root/held"
  for _ in \$(seq 1 300); do
    [ ! -e "\$root/go" ] || break
    sleep 0.1
  done
fi
exec "$c103_git" "\$@"
SHIM
chmod +x "$c103t/shim/git"
(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub) >"$c103t/first" 2>&1 &
c103t_pid=$!
for _ in $(seq 1 200); do
  [ ! -e "$c103t/held" ] || break
  sleep 0.1
done
out="$(cd "$c103t/super" && SUBMODULE_INIT_LOCK_WAIT=1 "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a second run exits UNKNOWN (2) while the first is still working" \
  "$([[ -e "$c103t/held" && $rc -eq 2 && "$out" == *"another run"* && ! -e "$c103t/super/moved/sub/file.txt" ]] &&
    echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c103t/super" && SUBMODULE_INIT_LOCK_WAIT=1 "$helper" --advance moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: --advance exits UNKNOWN (2) too while another run is still working" \
  "$([[ -e "$c103t/held" && $rc -eq 2 && "$out" == *"another run"* ]] && echo yes || echo no)" "rc=$rc $out"
(cd "$c103t/super" && "$helper" moved/sub) >"$c103t/second" 2>&1 &
c103t_pid2=$!
: >"$c103t/go"
wait "$c103t_pid" && rc=0 || rc=$?
wait "$c103t_pid2" && rc2=0 || rc2=$?
report "moved: a second run that waits for the first leaves the finished checkout alone" \
  "$([[ $rc -eq 0 && $rc2 -eq 0 && -f "$c103t/super/moved/sub/file.txt" && -f "$c103t/super/moved/sub/.git" &&
    "$(cat "$c103t/second")" != *"checked out"* ]] && echo yes || echo no)" \
  "rc=$rc rc2=$rc2 $(cat "$c103t/first" "$c103t/second")"

# Kill only the script while its Git child is still working. The shim holds
# the child until check_locked_retry releases it.
interrupt_move() {
  local root=$1 pid
  shift
  (cd "$root/super" && PATH="$root/shim:$PATH" exec "$helper" "$@" moved/sub) >"$root/first" 2>&1 &
  pid=$!
  for _ in $(seq 1 200); do
    [ ! -e "$root/held" ] || break
    sleep 0.1
  done
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null || true
}

check_locked_retry() {
  local root=$1 label=$2 result code
  shift 2
  result="$(cd "$root/super" && SUBMODULE_INIT_LOCK_WAIT=1 "$helper" "$@" moved/sub 2>&1)" && code=0 || code=$?
  report "$label" \
    "$([[ -e "$root/held" && $code -eq 2 && "$result" == *"another run"* ]] && echo yes || echo no)" \
    "rc=$code $result $(cat "$root/first")"
  : >"$root/go"
}

# Killing only the script leaves git running. A retry must wait for that git, not work next to it.
c103t="$tmp/c103t20"
mk_moved "$c103t"
mkdir -p "$c103t/shim"
cp "$tmp/c103t16/shim/git" "$c103t/shim/git"
interrupt_move "$c103t"
check_locked_retry "$c103t" \
  "moved: a retry exits UNKNOWN (2) while the git of a killed run still works"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: once that git ends, the retry finishes the move" \
  "$([[ $rc -eq 0 && -z "$(changes_in -C "$c103t/super/moved/sub")" &&
  "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$(git -C "$c103t/super" rev-parse :moved/sub)" &&
  ! -e "$c103t/super/.git/$c103_mark" ]] && echo yes || echo no)" "rc=$rc $out"

# The pinned commit can be fetched even where the configured branches cannot.
c103t="$tmp/c103t21"
mk_moved "$c103t"
pin_newer "$c103t"
git config -f "$c103t/super/.git/modules/sub/config" remote.origin.fetch "+refs/heads/gone:refs/remotes/origin/gone"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a configured branch that is gone does not stop the pinned commit from being fetched" \
  "$([[ $rc -eq 0 &&
    "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$(git -C "$c103t/super" rev-parse :moved/sub)" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# The pin can change after the checks. Commits that only the old pin named must not be lost quietly, and the
# printed command must keep them even when a branch is named like that commit.
c103t="$tmp/c103t22"
mk_moved "$c103t"
c103t_old="$(git -C "$c103t/super" rev-parse :moved/sub)"
git -C "$c103t/super/sub" checkout -q --detach
echo detached >"$c103t/super/sub/file.txt"
git -C "$c103t/super/sub" commit -q -a -m detached
c103t_kept="$(git -C "$c103t/super/sub" rev-parse HEAD)"
git -C "$c103t/super/sub" update-ref "refs/heads/$c103t_kept" "$c103t_old"
git -C "$c103t/super" update-index --cacheinfo "160000,$c103t_kept,moved/sub"
mkdir -p "$c103t/shim"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "submodule update" ]; then
  "$c103_git" update-index --cacheinfo "160000,$c103t_old,moved/sub"
fi
exec "$c103_git" "\$@"
SHIM
chmod +x "$c103t/shim/git"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a pin that changes during the move is refused (exit 1) when it leaves commits on no branch" \
  "$([[ $rc -eq 1 && "$out" == *"1 commit(s) on no branch"* ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a re-run before those commits are kept is refused too (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"1 commit(s) on no branch"* ]] && echo yes || echo no)" "rc=$rc $out"
c103t_fix="$(advised "$out" "keep them with" ", then re-run")"
c103t_fixed="$(cd "$c103t/super" && bash -c "${c103t_fix:-false}" 2>&1)" && fix_rc=0 || fix_rc=$?
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: the printed command keeps exactly that commit, and a re-run finishes" \
  "$([[ $fix_rc -eq 0 && $rc -eq 0 &&
    "$(git -C "$c103t/super/moved/sub" rev-parse "refs/heads/kept-${c103t_kept:0:12}" \
      2>/dev/null)" == "$c103t_kept" ]] &&
    echo yes || echo no)" "rc=$rc $c103t_fix: $c103t_fixed $out"

# The same when git moves HEAD and then fails, so the run that knew the commit never gets to its last check.
c103t="$tmp/c103t23"
mk_moved "$c103t"
c103t_old="$(git -C "$c103t/super" rev-parse :moved/sub)"
git -C "$c103t/super/sub" checkout -q --detach
echo detached >"$c103t/super/sub/file.txt"
git -C "$c103t/super/sub" commit -q -a -m detached
c103t_kept="$(git -C "$c103t/super/sub" rev-parse HEAD)"
git -C "$c103t/super" update-index --cacheinfo "160000,$c103t_kept,moved/sub"
mkdir -p "$c103t/shim" "$c103t/super/.git/modules/sub/hooks"
sed "s/$(git -C "$tmp/c103t22/super" rev-parse :moved/sub)/$c103t_old/" "$tmp/c103t22/shim/git" >"$c103t/shim/git"
printf '#!/bin/sh\nexit 1\n' >"$c103t/super/.git/modules/sub/hooks/post-checkout"
chmod +x "$c103t/shim/git" "$c103t/super/.git/modules/sub/hooks/post-checkout"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a hook that fails after git moved HEAD exits UNKNOWN (2)" \
  "$([[ $rc -eq 2 && "$(git -C "$c103t/super/.git/modules/sub" --git-dir=. rev-parse HEAD)" == "$c103t_old" ]] &&
    echo yes || echo no)" "rc=$rc $out"
rm "$c103t/super/.git/modules/sub/hooks/post-checkout"
out="$(cd "$c103t/super" && "$helper" --advance moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: --advance refuses a checkout that an earlier run did not finish (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"did not finish populating"* ]] && echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: the next run still refuses to leave the commits that the failed one left (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"branch kept-${c103t_kept:0:12} "* ]] && echo yes || echo no)" "rc=$rc $out"
# Until then git must not prune them, and once they are kept nothing of this script may stay behind.
c103t_git_dir="$c103t/super/.git/modules/sub"
git -C "$c103t_git_dir" --git-dir=. --work-tree=. reflog expire --expire-unreachable=now --all
git -C "$c103t_git_dir" --git-dir=. --work-tree=. prune --expire=now
c103t_fix="$(advised "$out" "keep them with" ", then re-run")"
c103t_fixed="$(cd "$c103t/super" && bash -c "${c103t_fix:-false}" 2>&1)" && rc=0 || rc=$?
report "moved: the commits survive a prune until they are kept" \
  "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $c103t_fix: $c103t_fixed"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
c103t_refs="$(git --git-dir="$c103t_git_dir" for-each-ref refs/submodule-init 2>&1)" ||
  c103t_refs="unreadable: $c103t_refs"
report "moved: a finished move leaves no reference of its own" \
  "$([[ $rc -eq 0 && -z "$c103t_refs" ]] && echo yes || echo no)" "rc=$rc refs=$c103t_refs $out"

# A module directory that cannot be searched is not a new clone: the recorded commits must stay recorded.
# Root can search anything, so this proves nothing there.
if [ "$(id -u)" -ne 0 ]; then
  c103t="$tmp/c103t24"
  mk_moved "$c103t"
  mark_unfinished "$c103t/super"
  echo 1111111111111111111111111111111111111111 >"$c103t/super/.git/$c103_mark"
  chmod 0600 "$c103t/super/.git/modules/sub"
  out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  chmod 0700 "$c103t/super/.git/modules/sub"
  report "moved: an unsearchable module directory exits UNKNOWN (2) and keeps the recorded commits" \
    "$([[ $rc -eq 2 && "$out" == *"could not look inside the module directory"* &&
      "$(cat "$c103t/super/.git/$c103_mark")" == 1111111111111111111111111111111111111111 ]] &&
      echo yes || echo no)" "rc=$rc $out"
  # Nor may --advance take an unfinished run it cannot see for none.
  chmod 0600 "$c103t/super/.git/submodule-init"
  out="$(cd "$c103t/super" && "$helper" --advance moved/sub 2>&1)" && rc=0 || rc=$?
  chmod 0700 "$c103t/super/.git/submodule-init"
  report "moved: --advance exits UNKNOWN (2) when the record of an unfinished run cannot be reached" \
    "$([[ $rc -eq 2 && "$out" == *"could not write"* ]] && echo yes || echo no)" "rc=$rc $out"
fi

# Git takes a branch that is named exactly like the pinned commit for that commit.
c103t="$tmp/c103t26"
mk_moved "$c103t"
pin_newer "$c103t"
c103t_pin="$(git -C "$c103t/super" rev-parse :moved/sub)"
git -C "$c103t/super/sub" update-ref "refs/heads/$c103t_pin" HEAD
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a checkout at a branch named like the pinned commit is refused (exit 1) and stays unfinished" \
  "$([[ $rc -eq 1 && "$out" == *"not at its pinned commit $c103t_pin"* && -e "$c103t/super/.git/$c103_mark" ]] &&
    echo yes || echo no)" "rc=$rc $out"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: the re-run finishes that one at the pinned commit" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_pin" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# When only the script is killed, the checkout of --advance keeps the lock too.
c103t="$tmp/c103t27"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
pin_newer "$c103t"
git -C "$c103t/super" commit -q -m newer
mkdir -p "$c103t/shim"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
if [[ " \$* " == *" checkout "*" --detach "* ]]; then
  : >"$c103t/held"
  for _ in \$(seq 1 300); do
    [ ! -e "$c103t/go" ] || break
    sleep 0.1
  done
fi
exec "$c103_git" "\$@"
SHIM
chmod +x "$c103t/shim/git"
interrupt_move "$c103t" --advance
check_locked_retry "$c103t" \
  "moved: --advance exits UNKNOWN (2) while the checkout of a killed one still works" --advance
out="$(cd "$c103t/super" && "$helper" --advance moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: once that checkout ends, --advance succeeds" "$([[ $rc -eq 0 ]] && echo yes || echo no)" "rc=$rc $out"

# The same while git records the new path: a late write could undo what the next run records.
c103t="$tmp/c103t28"
mk_moved "$c103t"
mkdir -p "$c103t/shim"
sed "s/ checkout \"\*\" --detach /\/config.worktree core.worktree \"*\"\/moved\/sub /; s/c103t27/c103t28/g" \
  "$tmp/c103t27/shim/git" >"$c103t/shim/git"
chmod +x "$c103t/shim/git"
interrupt_move "$c103t"
check_locked_retry "$c103t" \
  "moved: a retry exits UNKNOWN (2) while a killed run's git still records the path"

# The same while git removes the reference that kept a commit: the next run could need the same one.
c103t="$tmp/c103t31"
mk_moved "$c103t"
git -C "$c103t/super/sub" checkout -q --detach
mkdir -p "$c103t/shim"
sed "s/ checkout \"\*\" --detach / update-ref -d /; s/c103t27/c103t31/g" "$tmp/c103t27/shim/git" >"$c103t/shim/git"
chmod +x "$c103t/shim/git"
interrupt_move "$c103t"
check_locked_retry "$c103t" \
  "moved: another run exits UNKNOWN (2) while a killed run's git still removes its reference" --advance

# Two spellings of a submodule's name that lead to one module directory share the lock and the marker.
c103t="$tmp/c103t29"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
mark_unfinished "$c103t/super"
for c103t_name in ./sub .//./sub; do
  c103t_section="$(git config -f "$c103t/super/.gitmodules" --name-only --get-regexp '\.path$' | sed 's/\.path$//')"
  git config -f "$c103t/super/.gitmodules" --rename-section "$c103t_section" "submodule.$c103t_name"
  out="$(cd "$c103t/super" && "$helper" --advance moved/sub 2>&1)" && rc=0 || rc=$?
  report "moved: an unfinished run is found under the name $c103t_name too" \
    "$([[ $rc -eq 1 && "$out" == *"did not finish populating"* ]] && echo yes || echo no)" "rc=$rc $out"
done

# Names that differ only in case do so exactly where the disk ignores case, whatever git's setting says.
c103t_same=no
[ ! -e "$c103t/super/.GIT" ] || c103t_same=yes
git config -f "$c103t/super/.gitmodules" --rename-section "submodule.$c103t_name" submodule.SUB
for c103t_ignore in true false; do
  git -C "$c103t/super" config core.ignorecase "$c103t_ignore"
  out="$(cd "$c103t/super" && "$helper" --advance moved/sub 2>&1)" && rc=0 || rc=$?
  c103t_found=no
  [[ "$out" != *"did not finish populating"* ]] || c103t_found=yes
  report "moved: the disk decides whether a name in another case is the same (core.ignorecase=$c103t_ignore)" \
    "$([[ "$c103t_found" == "$c103t_same" ]] && echo yes || echo no)" "same=$c103t_same rc=$rc $out"
done
# A name with a slash has its own lock.
git config -f "$c103t/super/.gitmodules" --rename-section submodule.SUB "submodule.sub/state.lock"
out="$(cd "$c103t/super" && "$helper" --advance moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a name with a slash has its own lock" \
  "$([[ -e "$c103t/super/.git/submodule-init/sub/sub/state.lock/state.lock" &&
    "$out" != *"did not finish populating"* ]] && echo yes || echo no)" "rc=$rc $out"

# The pin moved on after a run was stopped, to a commit that is not here yet.
c103t="$tmp/c103t32"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
mark_unfinished "$c103t/super"
pin_newer "$c103t"
c103t_pin="$(git -C "$c103t/super" rev-parse :moved/sub)"
mv "$c103t/remote-sub" "$c103t/away"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a newer pin that cannot be fetched exits UNKNOWN (2)" \
  "$([[ $rc -eq 2 && "$out" == *"could not fetch commit $c103t_pin"* ]] && echo yes || echo no)" "rc=$rc $out"
mv "$c103t/away" "$c103t/remote-sub"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a re-run finishes at a pin that was not here yet" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_pin" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# A name can be as long as one folder's name can be.
c103t="$tmp/c103t33"
mk_moved "$c103t"
printf -v c103t_name '%0250d' 0
git clone -q "$c103t/super" "$c103t/fresh"
git config -f "$c103t/fresh/.gitmodules" --rename-section submodule.sub "submodule.$c103t_name"
out="$(cd "$c103t/fresh" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a submodule with a long name is populated" \
  "$([[ $rc -eq 0 && -f "$c103t/fresh/moved/sub/file.txt" && -d "$c103t/fresh/.git/modules/$c103t_name" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# Without an index, only a run that was stopped is finished, and it needs the pinned commit here too. In a git hook,
# GIT_INDEX_FILE must not be taken for the submodule's index.
c103t="$tmp/c103t34"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
pin_newer "$c103t"
c103t_pin="$(git -C "$c103t/super" rev-parse :moved/sub)"
git -C "$c103t/super/moved/sub" checkout -q -b feat
c103t_old="$(git -C "$c103t/super/moved/sub" rev-parse HEAD)"
rm "$c103t/super/.git/modules/sub/index" "$c103t/super/moved/sub/file.txt"
echo mine >"$c103t/super/moved/sub/mine.txt"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
c103t_fix="$(advised "$out" "rebuild the index with" ", which changes")"
report "a checkout without an index that no run left is refused (exit 1) and stays on its branch" \
  "$([[ $rc -eq 1 && -n "$c103t_fix" && ! -e "$c103t/super/.git/$c103_mark" &&
    "$(git -C "$c103t/super/moved/sub" branch --show-current)" == feat ]] && echo yes || echo no)" "rc=$rc $out"
c103t_fixed="$(cd "$c103t/super" && bash -c "${c103t_fix:-false}" 2>&1)" && fix_rc=0 || fix_rc=$?
report "the advised reset rebuilds that index at the same commit" \
  "$([[ $fix_rc -eq 0 && "$(git -C "$c103t/super/moved/sub" ls-files --deleted)" == file.txt &&
  "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_old" ]] &&
    echo yes || echo no)" "rc=$fix_rc $c103t_fix: $c103t_fixed"
rm "$c103t/super/.git/modules/sub/index"
mark_unfinished "$c103t/super"
out="$(cd "$c103t/super" && GIT_INDEX_FILE="$(real_dir "$c103t/super")/.git/index" "$helper" moved/sub 2>&1)" &&
  rc=0 || rc=$?
report "moved: a checkout without an index is finished at a pin that was not here yet" \
  "$([[ $rc -eq 0 && -f "$c103t/super/moved/sub/file.txt" && -f "$c103t/super/moved/sub/mine.txt" &&
    ! -e "$c103t/super/.git/$c103_mark" &&
    "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_pin" ]] && echo yes || echo no)" "rc=$rc $out"
rm "$c103t/super/moved/sub/file.txt"
out="$(cd "$c103t/super" && GIT_INDEX_FILE="$(real_dir "$c103t/super")/.git/index" "$helper" moved/sub 2>&1)" &&
  rc=0 || rc=$?
report "moved: a refusal says to leave out an inherited GIT_INDEX_FILE" \
  "$([[ $rc -eq 1 && "$out" == *"are missing"* && "$out" == *"env -u GIT_INDEX_FILE'"* ]] && echo yes || echo no)" \
  "rc=$rc $out"

# While a merge conflict leaves no pinned commit, nothing can be checked out.
rm "$c103t/super/.git/modules/sub/index"
mark_unfinished "$c103t/super"
printf '160000 %s 1\tmoved/sub\n160000 %s 2\tmoved/sub\n' "$c103t_pin" "$c103t_pin" >"$c103t/stages"
git -C "$c103t/super" update-index --force-remove moved/sub
git -C "$c103t/super" update-index --index-info <"$c103t/stages"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a missing index and no readable pin exit UNKNOWN (2)" \
  "$([[ $rc -eq 2 && "$out" == *"could not read the commit"* ]] && echo yes || echo no)" "rc=$rc $out"

# The pin moves on while a retry checks an unfinished run: that run is not finished at the old one.
c103t="$tmp/c103t35"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
mark_unfinished "$c103t/super"
(cd "$c103t/remote-sub" && echo newer >file.txt && git commit -q -a -m newer)
c103t_pin="$(git -C "$c103t/remote-sub" rev-parse HEAD)"
mkdir -p "$c103t/shim"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
if [[ " \$* " == *" ls-files --deleted "* ]]; then
  "$c103_git" -C "$(real_dir "$c103t/super")" update-index --cacheinfo "160000,$c103t_pin,moved/sub"
fi
exec "$c103_git" "\$@"
SHIM
chmod +x "$c103t/shim/git"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a retry does not finish at a pin that was replaced meanwhile (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"not at its pinned commit $c103t_pin"* && -e "$c103t/super/.git/$c103_mark" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# Git can be set to take nested submodules along in a checkout. Finishing a run leaves them, and work there, alone.
c103t="$tmp/c103t36"
mk_moved "$c103t"
git init -q "$c103t/nested"
git -C "$c103t/nested" commit -q --allow-empty -m one
(cd "$c103t/remote-sub" && git submodule add -q "$c103t/nested" nested && git commit -q -m "add nested")
git -C "$c103t/super" update-index --cacheinfo "160000,$(git -C "$c103t/remote-sub" rev-parse HEAD),moved/sub"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
git -C "$c103t/super/moved/sub" submodule update -q --init nested
c103t_nested="$(git -C "$c103t/super/moved/sub/nested" rev-parse HEAD)"
git -C "$c103t/nested" commit -q --allow-empty -m two
(cd "$c103t/remote-sub/nested" && git pull -q)
git -C "$c103t/remote-sub" commit -q -a -m "newer nested"
c103t_pin="$(git -C "$c103t/remote-sub" rev-parse HEAD)"
git -C "$c103t/super" update-index --cacheinfo "160000,$c103t_pin,moved/sub"
git -C "$c103t/super/moved/sub/nested" fetch -q
git -C "$c103t/super/moved/sub" config submodule.recurse true
mark_unfinished "$c103t/super"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: finishing a run does not touch a nested submodule, which stays listed (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"a nested submodule is listed"* &&
    "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_pin" &&
    "$(git -C "$c103t/super/moved/sub/nested" rev-parse HEAD)" == "$c103t_nested" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# A move with the same setting does not touch the nested submodule in the old folder, whose edits `ignore` can hide.
c103t="$tmp/c103t37"
mk_moved "$c103t"
git init -q "$c103t/nested"
echo one >"$c103t/nested/n.txt"
git -C "$c103t/nested" add n.txt
git -C "$c103t/nested" commit -q -m one
(cd "$c103t/remote-sub" && git submodule add -q "$c103t/nested" nested &&
  git config -f .gitmodules submodule.nested.ignore all && git commit -q -a -m "add nested")
git -C "$c103t/super/sub" pull -q
(cd "$c103t/super/sub" && "$helper" nested >/dev/null 2>&1)
git -C "$c103t/super" update-index --cacheinfo "160000,$(git -C "$c103t/remote-sub" rev-parse HEAD),moved/sub"
git -C "$c103t/super/sub" config submodule.recurse true
echo edited >"$c103t/super/sub/nested/n.txt"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: submodule.recurse does not reach a nested submodule in the old folder" \
  "$([[ $rc -eq 0 && "$(cat "$c103t/super/sub/nested/n.txt")" == edited && -f "$c103t/super/moved/sub/file.txt" &&
  ! -e "$c103t/super/moved/sub/nested/n.txt" ]] &&
    echo yes || echo no)" "rc=$rc $(cat "$c103t/super/sub/nested/n.txt" 2>&1) $out"

# A run that failed, after which someone finished the checkout with git and worked in it: it is theirs, also back on
# the branch and commit where the run started, and at the pinned commit. The same for a first clone that was stopped,
# also where git keeps no log of HEAD, and when only the script was killed, so that git completed the checkout.
for c103t_start in moved clone nolog killed; do
  for c103t_at in feat main pin; do
    [ "$c103t_start:$c103t_at" != nolog:main ] || continue
    c103t="$tmp/c103t38-$c103t_start-$c103t_at"
    mk_moved "$c103t"
    c103t_super="$c103t/super"
    if [ "$c103t_start" != moved ]; then
      c103t_super="$c103t/fresh"
      git clone -q "$c103t/super" "$c103t_super"
    fi
    git -C "$c103t/remote-sub" checkout -q -b newer
    git -C "$c103t/remote-sub" commit -q --allow-empty -m newer
    c103t_pin="$(git -C "$c103t/remote-sub" rev-parse HEAD)"
    git -C "$c103t/remote-sub" checkout -q -
    git -C "$c103t_super" update-index --cacheinfo "160000,$c103t_pin,moved/sub"
    mkdir -p "$c103t/shim"
    c103t_nolog=''
    [ "$c103t_start" != nolog ] || c103t_nolog='-c core.logAllRefUpdates=false'
    # The clone is made, but the checkout does not happen.
    cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "submodule update" ]; then
  if [ "$c103t_start" != moved ]; then
    mkdir -p "$c103t_super/.git/modules" &&
      "$c103_git" clone -q $c103t_nolog --no-checkout --separate-git-dir \\
        "$c103t_super/.git/modules/sub" "$c103t/remote-sub" "$c103t/scrap"
  fi
  exit 1
fi
exec "$c103_git" "\$@"
SHIM
    chmod +x "$c103t/shim/git"
    out="$(cd "$c103t_super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
    report "moved: a run in which git fails leaves its record ($c103t_start, $c103t_at)" \
      "$([[ $rc -eq 2 && -s "$c103t_super/.git/$c103_mark" ]] && echo yes || echo no)" "rc=$rc $out"
    c103t_branch="$(git -C "$c103t_super/.git/modules/sub" --git-dir=. --work-tree=. branch --show-current)"
    [ "$c103t_start" != killed ] || echo new >"$c103t_super/.git/$c103_mark"
    git -C "$c103t_super" submodule update -q --init moved/sub
    case "$c103t_at" in
    feat) git -C "$c103t_super/moved/sub" checkout -q -b feat ;;
    main) git -C "$c103t_super/moved/sub" checkout -q "$c103t_branch" ;;
    esac
    # Once without an edit: the files are the same at each of these commits.
    [ "$c103t_at" = main ] || echo staged >"$c103t_super/moved/sub/file.txt"
    git -C "$c103t_super/moved/sub" add file.txt
    c103t_staged="$(git -C "$c103t_super/moved/sub" diff --cached --name-only)"
    cp "$c103t_super/.git/modules/sub/HEAD" "$c103t/before"
    c103t_mine="$(git -C "$c103t_super/moved/sub" rev-parse HEAD)"
    out="$(cd "$c103t_super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
    report "moved: a checkout someone finished and worked in stays where it is ($c103t_start, $c103t_at)" \
      "$([[ $rc -eq 0 && "$(git -C "$c103t_super/moved/sub" rev-parse HEAD)" == "$c103t_mine" && -n "$c103t_branch" &&
      "$(git -C "$c103t_super/moved/sub" diff --cached --name-only)" == "$c103t_staged" &&
      ! -e "$c103t_super/.git/$c103_mark" ]] &&
        cmp -s "$c103t/before" "$c103t_super/.git/modules/sub/HEAD" && echo yes || echo no)" "rc=$rc $out"
  done
done

# Git was stopped while it moved HEAD: the files, the index and HEAD's log are new, HEAD is not.
c103t="$tmp/c103t40"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
pin_newer "$c103t"
c103t_git_dir="$c103t/super/.git/modules/sub"
cp "$c103t_git_dir/HEAD" "$c103t/before"
mark_unfinished "$c103t/super"
git -C "$c103t/super" submodule update -q --init moved/sub
cp "$c103t/before" "$c103t_git_dir/HEAD"
: >"$c103t_git_dir/HEAD.lock"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a checkout in which git was stopped while it moved HEAD is refused (UNKNOWN, exit 2)" \
  "$([[ $rc -eq 2 && "$out" == *"HEAD.lock' exists"* && -s "$c103t/super/.git/$c103_mark" ]] &&
    cmp -s "$c103t/before" "$c103t_git_dir/HEAD" && echo yes || echo no)" "rc=$rc $out"
rm "$c103t_git_dir/HEAD.lock"
c103t_pin="$(git -C "$c103t/super" rev-parse :moved/sub)"
git -C "$c103t/super/moved/sub" checkout -q --detach "$c103t_pin"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: once git has checked out that commit, a re-run accepts it" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_pin" &&
  -z "$(changes_in -C "$c103t/super/moved/sub")" &&
  ! -e "$c103t/super/.git/$c103_mark" ]] && echo yes || echo no)" "rc=$rc $out"

# A HEAD's log that cannot be read proves nothing.
c103t="$tmp/c103t41"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
mark_unfinished "$c103t/super"
mkdir -p "$c103t/shim"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
case " \$* " in *" reflog "*) exit 128 ;; esac
exec "$c103_git" "\$@"
SHIM
chmod +x "$c103t/shim/git"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a log of HEAD that cannot be read is UNKNOWN (exit 2)" \
  "$([[ $rc -eq 2 && -s "$c103t/super/.git/$c103_mark" ]] && echo yes || echo no)" "rc=$rc $out"

# Only the script was killed, and git then completed the run, but not with what is pinned: it took a branch that is
# named exactly like the pinned commit, or left files out of a sparse checkout.
for c103t_case in branch sparse; do
  c103t="$tmp/c103t42-$c103t_case"
  mk_moved "$c103t"
  (cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
  pin_newer "$c103t"
  c103t_pin="$(git -C "$c103t/super" rev-parse :moved/sub)"
  mark_unfinished "$c103t/super"
  if [ "$c103t_case" = branch ]; then
    git -C "$c103t/super/moved/sub" branch "$c103t_pin" 2>/dev/null
    git -C "$c103t/super/moved/sub" checkout -q "$c103t_pin" -- 2>/dev/null
  else
    git -C "$c103t/super" submodule update -q --init moved/sub
    git -C "$c103t/super/moved/sub" update-index --skip-worktree file.txt
    rm "$c103t/super/moved/sub/file.txt"
  fi
  out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  report "moved: a run git completed with something else than what is pinned is refused ($c103t_case, exit 1)" \
    "$([[ $rc -eq 1 && "$out" != *"isolated ✓"* && -e "$c103t/super/.git/$c103_mark" ]] && echo yes || echo no)" \
    "rc=$rc $out"
done

# Someone switches to a branch while the pinned commit is being fetched.
c103t="$tmp/c103t43"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
pin_newer "$c103t"
mark_unfinished "$c103t/super"
mkdir -p "$c103t/shim"
cat >"$c103t/shim/git" <<SHIM
#!/usr/bin/env bash
"$c103_git" "\$@"
rc=\$?
case " \$* " in *" fetch "*) "$c103_git" -C "$c103t/super/moved/sub" checkout -q -b mine 2>/dev/null ;; esac
exit \$rc
SHIM
chmod +x "$c103t/shim/git"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a branch someone switches to while the pin is fetched is left alone (exit 2)" \
  "$([[ $rc -eq 2 && "$(git -C "$c103t/super/moved/sub" branch --show-current)" == mine ]] && echo yes || echo no)" \
  "rc=$rc $out"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a re-run leaves that branch alone too" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/super/moved/sub" branch --show-current)" == mine ]] && echo yes || echo no)" \
  "rc=$rc $out"

# Someone switches away and back within a second of the run, so the newest entry of HEAD's log is the same.
c103t="$tmp/c103t44"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
c103t_mine="$(git -C "$c103t/super/moved/sub" rev-parse HEAD)"
(
  cd "$c103t/super/moved/sub"
  git branch start
  git checkout -q start
  export GIT_COMMITTER_DATE='2001-01-01T00:00:00Z'
  git checkout -q --detach "$c103t_mine"
  mark_unfinished "$c103t/super"
  git checkout -q start
  git checkout -q --detach "$c103t_mine"
)
pin_newer "$c103t"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a checkout someone used within a second of the run stays at its commit" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/super/moved/sub" rev-parse HEAD)" == "$c103t_mine" ]] && echo yes || echo no)" \
  "rc=$rc $out"

# A branch whose commit cannot be read is not a branch without one.
c103t="$tmp/c103t45"
mk_moved "$c103t"
(cd "$c103t/super" && "$helper" moved/sub >/dev/null 2>&1)
git -C "$c103t/super/moved/sub" checkout -q -b mine
mark_unfinished "$c103t/super"
echo 1111111111111111111111111111111111111111 >"$c103t/super/.git/modules/sub/refs/heads/mine"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a branch whose commit cannot be read is UNKNOWN (exit 2)" \
  "$([[ $rc -eq 2 && -e "$c103t/super/.git/$c103_mark" ]] && echo yes || echo no)" "rc=$rc $out"

# In a git hook, GIT_DIR names the superproject too, and must not hide changes in the old folder.
c103t="$tmp/c103t39"
mk_moved "$c103t"
echo edited >"$c103t/super/sub/file.txt"
out="$(cd "$c103t/super" && GIT_DIR="$(real_dir "$c103t/super")/.git" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: an inherited GIT_DIR does not hide changes in the old folder (exit 1)" \
  "$([[ $rc -eq 1 && ! -e "$c103t/super/moved/sub/.git" && ! -e "$c103t/super/.git/$c103_mark" &&
    "$out" == *"env -u GIT_DIR'"* ]] && echo yes || echo no)" "rc=$rc $out"

# In a git hook, GIT_INDEX_FILE names the superproject's index. It says nothing about the submodule's.
c103t="$tmp/c103t30"
mk_moved "$c103t"
out="$(cd "$c103t/super" && GIT_INDEX_FILE="$(real_dir "$c103t/super")/.git/index" "$helper" moved/sub 2>&1)" &&
  rc=0 || rc=$?
report "moved: an inherited GIT_INDEX_FILE is not taken for the submodule's index" \
  "$([[ $rc -eq 0 && -f "$c103t/super/moved/sub/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# Git refuses a symbolic link in the new path, so the old checkout must not be pointed there first.
for c103t_link in sub parent; do
  c103t="$tmp/c103t25-$c103t_link"
  mk_moved "$c103t"
  mkdir -p "$c103t/real/sub"
  if [ "$c103t_link" = sub ]; then
    mkdir -p "$c103t/super/moved"
    rm -rf "$c103t/super/moved/sub"
    ln -s "$c103t/real/sub" "$c103t/super/moved/sub"
  else
    rm -rf "$c103t/super/moved"
    ln -s "$c103t/real" "$c103t/super/moved"
  fi
  cp "$c103t/super/.git/modules/sub/config.worktree" "$c103t/before"
  out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  report "moved: a symbolic link in the new path ($c103t_link) is refused (exit 1) and nothing is recorded" \
    "$([[ $rc -eq 1 && "$out" == *"is a symbolic link"* && ! -e "$c103t/super/.git/$c103_mark" ]] &&
      cmp -s "$c103t/before" "$c103t/super/.git/modules/sub/config.worktree" && echo yes || echo no)" "rc=$rc $out"
done

# A lock tool that cannot do this, like the `lockf` of older macOS versions, is not another run.
c103t="$tmp/c103t19"
mk_moved "$c103t"
mkdir -p "$c103t/shim"
printf '#!/bin/sh\necho "usage: lockf" >&2\nexit 64\n' >"$c103t/shim/flock"
chmod +x "$c103t/shim/flock"
out="$(cd "$c103t/super" && PATH="$c103t/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a lock tool that fails exits UNKNOWN (2) and is named, nothing populated" \
  "$([[ $rc -eq 2 && "$out" == *"the lock tool failed with exit 64"* && ! -e "$c103t/super/moved/sub/.git" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# A process that a git hook leaves in the background must not keep the lock after the run.
c103t="$tmp/c103t18"
mk_moved "$c103t"
mkdir -p "$c103t/super/.git/modules/sub/hooks"
cat >"$c103t/super/.git/modules/sub/hooks/post-checkout" <<HOOK
#!/bin/sh
[ ! -e "$c103t/hooked" ] || exit 0
sleep 30 >/dev/null 2>&1 &
echo \$! >"$c103t/hooked"
HOOK
chmod +x "$c103t/super/.git/modules/sub/hooks/post-checkout"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
out2="$(cd "$c103t/super" && SUBMODULE_INIT_LOCK_WAIT=1 "$helper" moved/sub 2>&1)" && rc2=0 || rc2=$?
report "moved: a background process from a git hook does not keep the lock" \
  "$([[ $rc -eq 0 && $rc2 -eq 0 ]] && kill -0 "$(cat "$c103t/hooked")" 2>/dev/null && echo yes || echo no)" \
  "rc=$rc rc2=$rc2 $out $out2"
kill "$(cat "$c103t/hooked" 2>/dev/null)" 2>/dev/null || true

# Git also accepts a submodule name that ends like one of this script's own files.
c103t="$tmp/c103t17"
mk_moved "$c103t"
(
  cd "$c103t/super"
  git submodule add -q --name sub.submodule-init-unfinished ../remote-sub other
  git submodule add -q --name sub.unfinished ../remote-sub another
)
out="$(cd "$c103t/super" && "$helper" moved/sub other another 2>&1)" && rc=0 || rc=$?
report "moved: other submodule names cannot stand in for the unfinished marker" \
  "$([[ $rc -eq 0 && -f "$c103t/super/moved/sub/file.txt" && ! -e "$c103t/super/.git/$c103_mark" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# With relative worktree records, a linked worktree is found, pinned and checked at its own path.
c103t="$tmp/c103t15"
mk_moved "$c103t"
c103t_admin="$c103t/super/.git/modules/sub/worktrees/live"
echo "../../../../../../live/.git" >"$c103t_admin/gitdir"
out="$(cd "$c103t/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a linked worktree with a relative record keeps its own path" \
  "$([[ $rc -eq 0 && "$(git -C "$c103t/live" rev-parse --show-toplevel)" == "$(real_dir "$c103t/live")" ]] &&
    echo yes || echo no)" "rc=$rc $out"
git config -f "$c103t_admin/config.worktree" core.worktree "$(real_dir "$c103t/super")/moved/sub"
out="$(cd "$c103t/super" && "$helper" --check moved/sub 2>&1)" && rc=0 || rc=$?
report "check: a colliding linked worktree with a relative record is refused (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"ISOLATION BROKEN"* ]] && echo yes || echo no)" "rc=$rc $out"

# 103u. A commit on a detached HEAD, which no branch names, is refused until the advised branch keeps it.
c103u="$tmp/c103u"
mk_moved "$c103u"
git -C "$c103u/super/sub" checkout -q --detach
echo mine >"$c103u/super/sub/file.txt"
git -C "$c103u/super/sub" commit -q -a -m mine
c103u_mine="$(git -C "$c103u/super/sub" rev-parse HEAD)"
out="$(cd "$c103u/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: commits on no branch are refused (exit 1), nothing changed" \
  "$([[ $rc -eq 1 && "$out" == *"1 commit(s) on no branch"* && ! -e "$c103u/super/moved/sub/.git" ]] &&
    echo yes || echo no)" "rc=$rc $out"
c103u_fix="$(advised "$out" "keep them with" ", then re-run")"
c103u_fixed="$(cd "$c103u/super" && bash -c "${c103u_fix:-false}" 2>&1)" && rc=0 || rc=$?
out="$(cd "$c103u/super" && "$helper" moved/sub 2>&1)" || rc=$?
report "moved: the advised branch keeps those commits and the next run completes" \
  "$([[ $rc -eq 0 && -f "$c103u/super/moved/sub/file.txt" &&
    -n "$(git -C "$c103u/super/moved/sub" branch --contains "$c103u_mine")" ]] && echo yes || echo no)" \
  "rc=$rc $c103u_fix: $c103u_fixed $out"

# 103v. Something else at the old path is not the old checkout and does not block the move: a file, a file in
# place of its parent, a link to the new folder, a plain folder, another repository.
for c103v_case in file parent link folder repo; do
  c103v="$tmp/c103v-$c103v_case"
  mk_moved "$c103v"
  rm -rf "$c103v/super/sub"
  case "$c103v_case" in
  file) echo file >"$c103v/super/sub" ;;
  parent)
    echo file >"$c103v/super/dir"
    git config -f "$c103v/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103v/super")/dir/sub"
    ;;
  link) ln -s moved/sub "$c103v/super/sub" ;;
  folder)
    mkdir "$c103v/super/sub"
    echo changed >"$c103v/super/root.txt"
    ;;
  repo)
    git clone -q "$c103v/remote-sub" "$c103v/super/sub"
    echo changed >"$c103v/super/sub/file.txt"
    ;;
  esac
  out="$(cd "$c103v/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  report "moved: a $c103v_case at the old path does not block the move" \
    "$([[ $rc -eq 0 && -f "$c103v/super/moved/sub/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"
done

# 103w. A stray shared path that names a dirty linked worktree is not an old checkout: populate, do not ask one
# session to commit the work of another. The stray value sits in the shared config, relative to it, as git leaves it.
c103w="$tmp/c103w"
mk_moved "$c103w"
rm -rf "$c103w/super/sub"
echo dirty >"$c103w/live/file.txt"
rm -f "$c103w/super/.git/modules/sub/config.worktree"
git config -f "$c103w/super/.git/modules/sub/config" core.worktree ../../../../live
out="$(cd "$c103w/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a dirty linked worktree named by a stray shared path does not block populating" \
  "$([[ $rc -eq 0 && -f "$c103w/super/moved/sub/file.txt" && "$(cat "$c103w/live/file.txt")" == dirty ]] &&
    echo yes || echo no)" "rc=$rc $out"

# The same relative shared value naming the real old checkout is still found, and its unstaged edit refused.
c103w="$tmp/c103w2"
mk_moved "$c103w"
rm -f "$c103w/super/.git/modules/sub/config.worktree"
git config -f "$c103w/super/.git/modules/sub/config" core.worktree ../../../sub
echo unstaged >"$c103w/super/sub/file.txt"
out="$(cd "$c103w/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: an unstaged edit in the old folder is refused (exit 1), nothing changed" \
  "$([[ $rc -eq 1 && "$out" == *"commit them there on a branch"* && ! -e "$c103w/super/moved/sub/.git" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# 103x. A submodule that moves up a level finds its old checkout inside the new folder. That is work to keep,
# never stray contents to remove.
c103x="$tmp/c103x"
mk_super "$c103x"
(
  cd "$c103x/super" && git mv sub tmp-sub && mkdir d && git mv tmp-sub d/s && git commit -q -m "nest sub" &&
    "$helper" d/s >/dev/null 2>&1
  pin=$(git rev-parse :d/s)
  git config -f .gitmodules submodule.sub.path d
  git update-index --force-remove d/s
  git update-index --add --cacheinfo "160000,$pin,d"
  git add .gitmodules
)
echo edit >"$c103x/super/d/s/file.txt"
out="$(cd "$c103x/super" && "$helper" d 2>&1)" && rc=0 || rc=$?
report "moved: an old checkout inside the new folder is to be kept, not removed (exit 1)" \
  "$([[ $rc -eq 1 && "$out" == *"still holds its old checkout"* && "$out" != *"stray contents"* ]] &&
    echo yes || echo no)" "rc=$rc $out"
mv "$c103x/super/d/s" "$c103x/kept"
out="$(cd "$c103x/super" && "$helper" d 2>&1)" && rc=0 || rc=$?
report "moved: once it is moved away, the new folder is populated and the edit survives" \
  "$([[ $rc -eq 0 && -f "$c103x/super/d/file.txt" && "$(cat "$c103x/kept/file.txt")" == edit ]] &&
    echo yes || echo no)" "rc=$rc $out"

# 103y. A link that cannot be removed is UNKNOWN with a message. Root can remove anything.
if [ "$(id -u)" -ne 0 ]; then
  c103y="$tmp/c103y"
  mk_moved "$c103y"
  mkdir -p "$c103y/super/moved/sub"
  echo "gitdir: $(real_dir "$c103y/super")/.git/modules/sub" >"$c103y/super/moved/sub/.git"
  git config -f "$c103y/super/.git/modules/sub/config.worktree" core.worktree "$(real_dir "$c103y/super")/moved/sub"
  rm -f "$c103y/super/.git/modules/sub/index"
  chmod 555 "$c103y/super/moved/sub"
  out="$(cd "$c103y/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
  chmod 755 "$c103y/super/moved/sub"
  report "moved: a git link that cannot be removed exits UNKNOWN (2)" \
    "$([[ $rc -eq 2 && "$out" == *"could not remove the unfinished"* ]] && echo yes || echo no)" "rc=$rc $out"
fi

# 103z. Populating uses the pinned commit itself where a replacement for it exists, and a path that
# .gitmodules registers twice stops before anything changes.
c103z="$tmp/c103z"
mk_moved "$c103z"
c103z_empty="$(git -C "$c103z/super/sub" commit-tree -m other "$(git -C "$c103z/super/sub" mktree </dev/null)")"
git -C "$c103z/super/sub" replace HEAD "$c103z_empty"
git config -f "$c103z/super/.gitmodules" submodule.twin.path moved/sub
echo unstaged >"$c103z/super/sub/file.txt"
out="$(cd "$c103z/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a path registered twice is not populated and keeps the old folder's edit" \
  "$([[ $rc -eq 2 && "$out" == *"register it more than once"* && "$(cat "$c103z/super/sub/file.txt")" == unstaged &&
  ! -e "$c103z/super/moved/sub/.git" ]] && echo yes || echo no)" "rc=$rc $out"
git config -f "$c103z/super/.gitmodules" --remove-section submodule.twin
git --no-replace-objects -C "$c103z/super/sub" checkout -q -- file.txt
out="$(cd "$c103z/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "moved: a replacement for the pin is not what gets checked out" \
  "$([[ $rc -eq 0 && -f "$c103z/super/moved/sub/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# 104. Going back to a commit from before a move. The old folder still has its files, but git follows the new one,
# so pointing git back at the old folder would pair its older files with a newer commit.
mk_moved_back() {
  mk_moved "$1"
  pin_newer "$1"
  (cd "$1/super" && git commit -q -m "newer sub" && "$helper" moved/sub >/dev/null 2>&1 &&
    git checkout -q HEAD~2 2>/dev/null)
}
c104="$tmp/c104"
mk_moved_back "$c104"
c104_config="$c104/super/.git/modules/sub/config.worktree"
c104_new="$(real_dir "$c104/super")/moved/sub"
report "move back precondition: the old folder has older files and git uses the new one" \
  "$([[ -f "$c104/super/sub/file.txt" && "$(git config -f "$c104_config" core.worktree)" == "$c104_new" &&
  "$(git -C "$c104_new" rev-parse HEAD)" != "$(git -C "$c104/super" rev-parse :sub)" ]] && echo yes || echo no)"
echo edit >"$c104_new/file.txt"
c104_old_file="$(cat "$c104/super/sub/file.txt")"
for c104_mode in "" --advance; do
  out="$(cd "$c104/super" && "$helper" ${c104_mode:+"$c104_mode"} sub 2>&1)" && rc=0 || rc=$?
  report "move back: the old folder is refused and git keeps using the new one (${c104_mode:-plain run})" \
    "$([[ $rc -eq 1 && "$out" == *"git uses '$c104_new'"* && "$out" != *"isolated ✓"* &&
      "$(git config -f "$c104_config" core.worktree)" == "$c104_new" && "$(cat "$c104_new/file.txt")" == edit &&
      "$(cat "$c104/super/sub/file.txt")" == "$c104_old_file" ]] && echo yes || echo no)" "rc=$rc $out"
done
mv "$c104/super/sub" "$c104/kept"
out="$(cd "$c104/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "move back: with the old folder moved away, an edit in the new one is still refused" \
  "$([[ $rc -eq 1 && "$out" == *"uncommitted changes"* && "$(cat "$c104_new/file.txt")" == edit ]] &&
    echo yes || echo no)" "rc=$rc $out"
git -C "$c104_new" checkout -q -- file.txt
out="$(cd "$c104/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "move back: after that, the old path is populated at its own pinned commit" \
  "$([[ $rc -eq 0 && "$(git -C "$c104/super/sub" rev-parse HEAD)" == "$(git -C "$c104/super" rev-parse :sub)" &&
  -z "$(changes_in -C "$c104/super/sub")" && -f "$c104/kept/file.txt" ]] && echo yes || echo no)" "rc=$rc $out"

# 104b. The same with the new folder deleted, or emptied: nothing is left to compare with except git's own commit.
for c104b_gone in deleted emptied; do
  c104b="$tmp/c104b-$c104b_gone"
  mk_moved_back "$c104b"
  rm -rf "$c104b/super/moved/sub"
  [ "$c104b_gone" = deleted ] || mkdir "$c104b/super/moved/sub"
  out="$(cd "$c104b/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
  report "move back: older files are refused when the new folder was $c104b_gone (exit 1)" \
    "$([[ $rc -eq 1 && "$out" == *"can be an older version"* ]] && echo yes || echo no)" "rc=$rc $out"
done

# 104c. `git mv` takes the files along and records the new folder itself, so that is only repaired, also with an edit.
c104c="$tmp/c104c"
mk_super "$c104c"
(cd "$c104c/super" && "$helper" sub >/dev/null 2>&1 && mkdir moved && echo edit >sub/file.txt && git mv sub moved/sub)
out="$(cd "$c104c/super" && "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "a submodule moved with 'git mv' is repaired and keeps an edit in it" \
  "$([[ $rc -eq 0 && "$(cat "$c104c/super/moved/sub/file.txt")" == edit &&
  "$(git -C "$c104c/super/moved/sub" rev-parse --show-toplevel)" == "$(real_dir "$c104c/super/moved/sub")" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# 104d. A `flock` that does not know the options exits 1, which is not another run holding the lock.
c104d="$tmp/c104d"
mk_super "$c104d"
mkdir -p "$c104d/shim"
printf '#!/bin/sh\necho "usage: flock" >&2\nexit 1\n' >"$c104d/shim/flock"
chmod +x "$c104d/shim/flock"
out="$(cd "$c104d/super" && PATH="$c104d/shim:$PATH" "$helper" sub 2>&1)" && rc=0 || rc=$?
report "a flock that fails with exit 1 is not reported as another run (exit 2)" \
  "$([[ $rc -eq 2 && "$out" == *"the lock tool failed with exit 1"* && "$out" != *"another run"* ]] &&
    echo yes || echo no)" "rc=$rc $out"

# 104e. With the new folder gone, `status` alone misses a file that the newer commit deleted, and a change in a file
# whose flag hides it. Build output that no commit has is no older file.
for c104e_case in deletes hides output; do
  c104e="$tmp/c104e-$c104e_case"
  mk_moved "$c104e"
  (
    cd "$c104e/remote-sub"
    case "$c104e_case" in
    deletes) git rm -q file.txt && echo other >other.txt && git add other.txt ;;
    hides) echo newer >file.txt && git add file.txt ;;
    output) echo other >other.txt && git add other.txt ;;
    esac
    git commit -q -m newer
  )
  git -C "$c104e/super/sub" fetch -q
  (
    cd "$c104e/super"
    git update-index --cacheinfo "160000,$(git -C ../remote-sub rev-parse HEAD),moved/sub"
    git commit -q -m "newer sub"
    "$helper" moved/sub >/dev/null 2>&1
    git checkout -q HEAD~2 2>/dev/null
  )
  # What is left is only the one difference under test.
  case "$c104e_case" in
  deletes) cp "$c104e/super/moved/sub/other.txt" "$c104e/super/sub/" ;;
  hides) git -C "$c104e/super/moved/sub" update-index --assume-unchanged file.txt ;;
  output) cp "$c104e/super/moved/sub/other.txt" "$c104e/super/sub/" && echo built >"$c104e/super/sub/output.bin" ;;
  esac
  rm -rf "$c104e/super/moved/sub"
  out="$(cd "$c104e/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
  case "$c104e_case" in
  deletes) c104e_want=1 c104e_text="some are in its pinned commit but not in the commit git is at" ;;
  hides) c104e_want=1 c104e_text="assume-unchanged can hide a difference" ;;
  output) c104e_want=0 c104e_text="isolated ✓" ;;
  esac
  report "move back: with the new folder gone, the old one is judged by more than status ($c104e_case)" \
    "$([[ $rc -eq $c104e_want && "$out" == *"$c104e_text"* ]] && echo yes || echo no)" "rc=$rc $out"
  [ "$c104e_want" -eq 1 ] || continue
  mv "$c104e/super/sub" "$c104e/kept"
  out="$(cd "$c104e/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
  report "move back: once that folder is moved away, the pinned commit is populated ($c104e_case)" \
    "$([[ $rc -eq 0 && -f "$c104e/super/sub/file.txt" && -z "$(changes_in -C "$c104e/super/sub")" ]] &&
      echo yes || echo no)" "rc=$rc $out"
done

# 104f. A stray shared path to a linked worktree that git no longer knows is repaired, not taken for unreadable.
c104f="$tmp/c104f"
mk_super "$c104f"
(cd "$c104f/super" && "$helper" sub >/dev/null 2>&1)
git -C "$c104f/super/sub" worktree add -q -b dead "$c104f/dead"
rm -rf "$c104f/super/.git/modules/sub/worktrees/dead"
git config -f "$c104f/super/.git/modules/sub/config.worktree" --unset core.worktree
git config -f "$c104f/super/.git/modules/sub/config" core.worktree "$(real_dir "$c104f/dead")"
out="$(cd "$c104f/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "a stray path to a linked worktree whose git directory is gone is repaired" \
  "$([[ $rc -eq 0 && "$(git -C "$c104f/super/sub" rev-parse --show-toplevel)" == "$(real_dir "$c104f/super/sub")" ]] &&
    echo yes || echo no)" "rc=$rc $out"

# 104g. With the new folder gone and a pin that was never fetched, the advice given leads to a populated folder.
c104g="$tmp/c104g"
mk_moved_back "$c104g"
git -C "$c104g/super/moved/sub" show HEAD:file.txt >"$c104g/super/sub/file.txt"
rm -rf "$c104g/super/moved/sub"
(cd "$c104g/remote-sub" && echo unfetched >file.txt && git commit -q -am unfetched)
c104g_pin="$(git -C "$c104g/remote-sub" rev-parse HEAD)"
(cd "$c104g/super" && git update-index --cacheinfo "160000,$c104g_pin,sub" && git commit -q -m "unfetched pin")
for c104g_mode in "" --advance; do
  out="$(cd "$c104g/super" && "$helper" ${c104g_mode:+"$c104g_mode"} sub 2>&1)" && rc=0 || rc=$?
  report "move back: a pin that is not fetched yet exits UNKNOWN (2) and says what to do (${c104g_mode:-plain run})" \
    "$([[ $rc -eq 2 && "$out" == *"may not be fetched yet"* && "$out" == *"out of the way and keep it"* ]] &&
      echo yes || echo no)" "rc=$rc $out"
done
mv "$c104g/super/sub" "$c104g/kept"
out="$(cd "$c104g/super" && "$helper" sub 2>&1)" && rc=0 || rc=$?
report "move back: following that advice fetches and populates the pinned commit" \
  "$([[ $rc -eq 0 && "$(git -C "$c104g/super/sub" rev-parse HEAD)" == "$c104g_pin" &&
  -z "$(changes_in -C "$c104g/super/sub")" ]] && echo yes || echo no)" "rc=$rc $out"

# 104h. In a git hook, GIT_INDEX_FILE names the superproject's index, which says nothing about the submodule's files.
c104h="$tmp/c104h"
mk_moved_back "$c104h"
git -C "$c104h/super/moved/sub" show HEAD:file.txt >"$c104h/super/sub/file.txt"
rm -rf "$c104h/super/moved/sub"
out="$(cd "$c104h/super" && GIT_INDEX_FILE="$c104h/super/.git/index" "$helper" sub 2>&1)" && rc=0 || rc=$?
report "move back: an inherited GIT_INDEX_FILE is not used for the submodule" \
  "$([[ $rc -eq 0 && "$out" == *"sub — isolated"* ]] && echo yes || echo no)" "rc=$rc $out"

# 104i. A stand-in for a locale in which `[a-z]` matches the `H` of an ordinary file, as ISO8859-1 ones do on macOS.
c104i="$tmp/c104i"
mk_moved "$c104i"
mkdir -p "$c104i/shim"
cat >"$c104i/shim/grep" <<SHIM
#!/usr/bin/env bash
if [ "\${LC_ALL:-}" != C ] && [ "\$*" = "-q ^[a-zS]" ]; then exec "$(command -v grep)" -q '^[a-zSH]'; fi
exec "$(command -v grep)" "\$@"
SHIM
chmod +x "$c104i/shim/grep"
out="$(cd "$c104i/super" && env -u LC_ALL PATH="$c104i/shim:$PATH" "$helper" moved/sub 2>&1)" && rc=0 || rc=$?
report "a locale in which [a-z] matches H hides no files" \
  "$([[ $rc -eq 0 && "$out" == *"moved/sub — isolated"* ]] && echo yes || echo no)" "rc=$rc $out"
report "every look for hidden files uses the one check that sets the locale" \
  "$([[ "$(grep -c '\[a-zS\]' "$helper")" -eq 1 ]] && echo yes || echo no)"

test_run_finished=1
if [[ $fail -ne 0 ]]; then
  echo "submodule-init self-test: FAILURES above" >&2
  exit 1
fi
echo "submodule-init self-test: all cases passed"
