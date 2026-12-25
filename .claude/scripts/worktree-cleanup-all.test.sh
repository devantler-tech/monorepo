#!/usr/bin/env bash
# test-inputs: .claude/scripts/test-partitions.sh .claude/scripts/test-partitions.test.sh
# test-inputs: .claude/scripts/worktree-claim-lib.shlib .claude/scripts/worktree-cleanup.sh
# test-inputs: .claude/scripts/worktree-cleanup.test.sh
# test-inputs: .claude/scripts/worktree-inventory-classify.sh
# test-inputs: .claude/scripts/worktree-inventory-classify.test.sh
# test-inputs: .claude/scripts/worktree-inventory-merged-check.sh
# test-inputs: .claude/scripts/worktree-inventory-merged-check.test.sh
# test-inputs: .claude/scripts/worktree-inventory-read-verdicts.tsv
# test-inputs: .claude/scripts/worktree-submodule-inventory.sh
# test-inputs: .claude/scripts/worktree-submodule-inventory.test.sh .github/workflows/ci.yaml
# test-inputs: AGENTS.md
# Contract tests for worktree-cleanup-all.sh — the multi-repo orchestrator.
#
# worktree-cleanup.test.sh covers the per-repo safety gates. The orchestrator carries
# contracts of its own that nothing else pins: the session-worktree root rewrite, the
# broken-isolation SKIP, per-repo manifest isolation, and abort-on-first-failure.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SUT="$SCRIPT_DIR/worktree-cleanup-all.sh"

# The default runs every group with the existing maximum-four-process driver.
# Parameter variants stay together, and listing creates no fixture.
if [ "$#" -eq 0 ]; then
  exec "$BASH" "$SCRIPT_DIR/test-partitions.sh" --suite "$SCRIPT_DIR/worktree-cleanup-all.test.sh"
fi
case "$1:$#" in
--list-cases:1 | --run-cases:3) ;;
*)
  echo 'worktree-cleanup-all.test: expected --list-cases or --run-cases MANIFEST RECEIPT' >&2
  exit 2
  ;;
esac
# The claim-tip sweep (#3590) reads GitHub; every case runs without it unless it names a stub.
export WORKTREE_CLEANUP_CLAIM_SWEEP=off
orchestrator_test_finished=0
on_orchestrator_exit() {
  local rc=$?
  if [ "$orchestrator_test_finished" != 1 ]; then
    echo 'worktree-cleanup-all.test: aborted before finishing' >&2
    rc=2
  fi
  exit "$rc"
}
trap on_orchestrator_exit EXIT

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  printf '  ok   %s\n' "$1"
}
bad() {
  fail=$((fail + 1))
  printf '  FAIL %s\n     %s\n' "$1" "${2:-}"
}

# A root repo with one submodule-like nested repo, each carrying a spent worktree.
make_root() {
  local root
  root=$(mktemp -d)
  root=$(cd "$root" && pwd -P)
  for r in main sub; do
    git init -q --bare "$root/$r.git"
  done
  git init -q -b main "$root/repo"
  git -C "$root/repo" config user.email t@t.t
  git -C "$root/repo" config user.name t
  echo base >"$root/repo/f"
  git -C "$root/repo" add f
  git -C "$root/repo" commit -qm base
  git -C "$root/repo" remote add origin "$root/main.git"
  git -C "$root/repo" push -q origin main

  # A nested independent repo standing in for a submodule, plus .gitmodules naming it.
  git init -q -b main "$root/repo/nested"
  git -C "$root/repo/nested" config user.email t@t.t
  git -C "$root/repo/nested" config user.name t
  echo n >"$root/repo/nested/g"
  git -C "$root/repo/nested" add g
  git -C "$root/repo/nested" commit -qm base
  git -C "$root/repo/nested" remote add origin "$root/sub.git"
  git -C "$root/repo/nested" push -q origin main
  printf '[submodule "nested"]\n\tpath = nested\n\turl = %s\n' https://github.com/devantler-tech/ksail.git \
    >"$root/repo/.gitmodules"
  # Register it as a REAL gitlink (mode 160000). The orchestrator requires this: a
  # .gitmodules entry alone can name an ordinary nested repository, which is not a
  # portfolio submodule and must not be swept.
  local nsha
  nsha=$(git -C "$root/repo/nested" rev-parse HEAD)
  git -C "$root/repo" update-index --add --cacheinfo "160000,$nsha,nested"
  git -C "$root/repo" add .gitmodules
  git -C "$root/repo" commit -qm "register nested as a submodule"
  git -C "$root/repo" push -q origin main

  for pair in "repo:spent-root" "repo/nested:spent-sub"; do
    local r=${pair%%:*} n=${pair##*:}
    mkdir -p "$root/$r/.claude/worktrees"
    git -C "$root/$r" worktree add -q -b "claude/$n" "$root/$r/.claude/worktrees/$n" main
    git -C "$root/$r" push -q origin "claude/$n"
    touch -t 202001010000 "$root/$r/.claude/worktrees/$n"
  done
  printf '%s' "$root"
}

# add_session_with_nested <root> <pushed|unpushed> [lane] [session path] — a pushed session
# worktree (default <root>/repo/.<lane>/worktrees/sess) whose submodule `nested` is populated
# (so its repository lives in the session's own admin dir) and holds a linked worktree `inner`
# of that submodule's repository. `unpushed` gives `inner` a commit no remote has. Both are aged
# past every threshold. `inner` sits in .claude/worktrees in either lane's session: that is
# where worktree-claim.sh puts the guide's `.claude/worktrees/maint-<runid>` for a submodule.
add_session_with_nested() {
  local root=$1 state=$2 lane=${3:-claude} sess=${4:-$1/repo/.${3:-claude}/worktrees/sess}
  local inner="$sess/nested/.claude/worktrees/inner"
  git -C "$root/repo" worktree add -q -b "$lane/sess" "$sess" main || return 1
  git -C "$root/repo" push -q origin "$lane/sess" || return 1
  git -C "$sess" config submodule.nested.url "$root/sub.git"
  git -C "$sess" -c protocol.file.allow=always submodule update --init -q nested >/dev/null 2>&1 ||
    return 1
  [ -d "$(git -C "$sess" rev-parse --absolute-git-dir)/modules/nested" ] || return 1
  git -C "$sess/nested" config user.email t@t.t && git -C "$sess/nested" config user.name t
  mkdir -p "$sess/nested/.claude/worktrees"
  git -C "$sess/nested" worktree add -q -b "$lane/inner" "$inner" HEAD || return 1
  if [ "$state" = unpushed ]; then
    echo local >"$inner/h" && git -C "$inner" add h && git -C "$inner" commit -qm "local only" ||
      return 1
  else
    git -C "$sess/nested" push -q origin "$lane/inner" || return 1
  fi
  touch -t 202001010000 "$inner" "$sess"
}

t_sweeps_worktrees_nested_in_session_submodules() {
  # #3673: nothing visited a worktree nested in a session worktree's submodule, so the
  # parent session worktree was kept forever. The nested pass must reap it (dry-run only
  # reports), and the same run's root sweep must then reap the freed parent.
  local name="sweeps a worktree nested in a session worktree's submodule, then its parent"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" dry out rc dry_kept
  dry=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 2>&1)
  [ -d "$sess/nested/.claude/worktrees/inner" ] && dry_kept=yes || dry_kept=NO
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  if grep -qx '### .claude/worktrees/sess/nested' <<<"$dry" && grep -q 'REAP  .*inner' <<<"$dry" &&
    [ "$dry_kept" = yes ] && [ "$rc" -eq 0 ] &&
    [ ! -e "$sess/nested/.claude/worktrees/inner" ] && [ ! -e "$sess" ] &&
    ls "$root/home/.claude/worktree-cleanup-manifests/"nested-sess-nested-*.tsv >/dev/null 2>&1; then
    ok "$name"
  else
    bad "$name" "rc=$rc dry_kept=$dry_kept inner=$([ -e "$sess/nested/.claude/worktrees/inner" ] && echo present || echo gone) sess=$([ -e "$sess" ] && echo present || echo gone)
$dry
---
$out"
  fi
  rm -rf "$root"
}

t_nested_sweep_never_salvages() {
  # A nested worktree's salvage refs would live in the session worktree's own submodule
  # repository, which dies with the parent. So the nested pass runs with salvage off: a
  # nested worktree holding a local-only commit is KEPT, even far past the salvage age,
  # and its parent stays with it.
  #
  # The work must look old enough to salvage, or this passes with salvage on too. Salvage
  # age counts ctime (#3642), which `touch` cannot backdate, so this test (only) runs with
  # a `stat` shim that answers a ctime query with the mtime, as worktree-cleanup.test.sh
  # does for its salvage fixtures.
  local name="the nested pass never salvages: a nested worktree with local-only work is kept"
  local root
  root=$(make_root)
  add_session_with_nested "$root" unpushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" out rc admin f
  local inner="$sess/nested/.claude/worktrees/inner" shim="$root/stat-shim"
  admin=$(git -C "$inner" rev-parse --absolute-git-dir)
  find "$inner" -mindepth 1 -exec touch -h -t 202001010000 {} + 2>/dev/null
  for f in "$admin/index" "$admin/logs/HEAD" "$inner"; do touch -t 202001010000 "$f"; done
  mkdir -p "$shim"
  cat >"$shim/stat" <<EOF
#!/usr/bin/env bash
args=()
for a in "\$@"; do
  case "\$a" in %Z) args+=(%Y) ;; %c) args+=(%m) ;; *) args+=("\$a") ;; esac
done
exec '$(command -v stat)' "\${args[@]}"
EOF
  chmod +x "$shim/stat"
  out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ -d "$sess/nested/.claude/worktrees/inner" ] && [ -d "$sess" ] &&
    [ -z "$(git -C "$sess/nested" for-each-ref refs/salvaged 2>/dev/null)" ] &&
    [ "$(git -C "$sess/nested/.claude/worktrees/inner" log -1 --format=%s 2>/dev/null)" = "local only" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_nested_failure_does_not_block_the_root_sweep() {
  # One session worktree's broken submodule repository must not stop every later sweep:
  # the run carries on to the root, and still exits non-zero so the failure is seen.
  local name="a failed nested sweep is reported, the root is still swept, and the run exits non-zero"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local inner="$root/repo/.claude/worktrees/sess/nested/.claude/worktrees/inner" out rc
  if [ "$(id -u)" -eq 0 ]; then
    printf '  skip %s (chmod cannot deny root)\n' "$name"
    rm -rf "$root"
    return
  fi
  chmod 000 "$inner" # the per-repo sweep cannot resolve this candidate and aborts
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 2>&1)
  rc=$?
  chmod 755 "$inner"
  if [ "$rc" -ne 0 ] && grep -q 'sweep of .claude/worktrees/sess/nested failed .* continuing' <<<"$out" &&
    grep -q 'REAP  .*spent-root' <<<"$out" && grep -q 'REAP  .*spent-sub' <<<"$out" &&
    grep -q 'a sweep failed or kept worktrees it could not judge' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_nested_listing_failure_exits_non_zero() {
  # A session worktree whose submodules cannot be listed is skipped, but that is a failure,
  # not a verdict: the root is still swept and the run must exit non-zero, or the scheduled
  # log (which keeps only a summary on success) would hide that the pass never ran there.
  local name="a session worktree whose submodules cannot be listed makes the run exit non-zero"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local shim="$root/git-shim" real_git out rc
  real_git=$(command -v git)
  mkdir -p "$shim"
  # Fail the parent metadata listing; every other git call passes through.
  cat >"$shim/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = -C ] && [ "\${2:-}" = '$root/repo/.claude/worktrees/sess' ] \\
   && [ "\${3:-}" = config ]; then
  exit 128
fi
exec '$real_git' "\$@"
EOF
  chmod +x "$shim/git"
  out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" dry-run 24 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q 'SKIP .claude/worktrees/sess (cannot list its submodules)' <<<"$out" &&
    grep -q 'cannot list the submodules of .claude/worktrees/sess .* exit non-zero' <<<"$out" &&
    grep -q 'REAP  .*spent-root' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_nested_resolution_failure_continues() {
  # A nested repository that stops resolving between listing and sweeping (a concurrent
  # session removed it) must not abort the run before the root: that is the disk-fill mode
  # the nested pass's continue policy exists to prevent.
  local name="a nested repository that cannot be resolved does not abort the run"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local shim="$root/git-shim" real_git out rc
  real_git=$(command -v git)
  mkdir -p "$shim"
  cat >"$shim/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = -C ] && [ "\${2:-}" = '$root/repo/.claude/worktrees/sess/nested' ] \\
   && [ "\${3:-}" = rev-parse ] && [ "\${4:-}" = --show-toplevel ]; then
  exit 128
fi
exec '$real_git' "\$@"
EOF
  chmod +x "$shim/git"
  out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" dry-run 24 2>&1)
  rc=$?
  if [ "$rc" -eq 2 ] && ! grep -q 'ABORTING' <<<"$out" &&
    grep -q 'cannot resolve repository at .*/sess/nested — continuing' <<<"$out" &&
    grep -q 'REAP  .*spent-root' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_nested_pass_skips_an_emptied_worktree_dir() {
  # The emptied .claude/worktrees a reap leaves behind must not cost a per-repo pass per run.
  local name="a submodule whose .claude/worktrees holds no linked worktree gets no nested pass"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" out
  git -C "$sess/nested" worktree remove -f "$sess/nested/.claude/worktrees/inner" &&
    [ -d "$sess/nested/.claude/worktrees" ] || {
    bad "$name" "FIXTURE: remove inner"
    rm -rf "$root"
    return
  }
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 2>&1)
  if ! grep -q '^### .claude/worktrees/sess/nested$' <<<"$out" && grep -q 'REAP  .*spent-root' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "$out"
  fi
  rm -rf "$root"
}

t_nested_pass_leaves_a_live_session_alone() {
  # The repo's own sweep keeps a session worktree a live process works in. Its nested
  # worktrees must be left with it, even when they alone would qualify.
  local name="the nested pass leaves a session worktree a live process works in alone"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" pid out rc
  (cd "$sess" && exec sleep 120) &
  pid=$!
  sleep 1
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  if [ "$rc" -eq 0 ] && [ -d "$sess/nested/.claude/worktrees/inner" ] &&
    grep -q 'SKIP .claude/worktrees/sess (a live process works inside it' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc inner=$([ -d "$sess/nested/.claude/worktrees/inner" ] && echo present || echo GONE) $out"
  fi
  rm -rf "$root"
}

t_nested_pass_refreshes_liveness_before_sweep() {
  # A process can enter the parent session after the first lsof read. The nested
  # worktree must remain when the latest read sees that session in use.
  local name="the nested pass rechecks parent liveness before sweeping its submodule"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" inner
  inner="$sess/nested/.claude/worktrees/inner"
  local shim="$root/shim" out rc
  mkdir -p "$shim"
  cat >"$shim/lsof" <<'EOF'
#!/usr/bin/env bash
count_file=${LSOF_COUNT_FILE:?}
count=$(cat "$count_file" 2>/dev/null || echo 0)
count=$((count + 1))
printf '%s\n' "$count" > "$count_file"
if [ "$count" -eq 1 ]; then
  printf 'n/tmp\n'
else
  printf 'n%s\n' "$LIVE_SESSION"
fi
EOF
  chmod +x "$shim/lsof"
  out=$(PATH="$shim:$PATH" LSOF_COUNT_FILE="$root/lsof-count" LIVE_SESSION="$sess" \
    HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ -d "$inner" ] &&
    grep -q 'SKIP .claude/worktrees/sess (a live process works inside it' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc inner=$([ -d "$inner" ] && echo present || echo GONE) $out"
  fi
  rm -rf "$root"
}

t_nested_pass_covers_submodule_session_worktrees() {
  # The same leak one level down: a session worktree of a main-checkout SUBMODULE whose own
  # submodule holds a nested worktree. The nested pass runs before every repository's sweep,
  # not only the root's.
  local name="the nested pass also covers session worktrees of the main checkout's submodules"
  local root
  root=$(make_root)
  local nested="$root/repo/nested" nsess="$root/repo/nested/.claude/worktrees/nsess"
  local inner2="$nsess/deep/.claude/worktrees/inner2" out rc
  if ! { git init -q -b main "$root/deepsrc" && echo d >"$root/deepsrc/d" &&
    git -C "$root/deepsrc" add d &&
    git -C "$root/deepsrc" -c user.email=t@t.t -c user.name=t commit -qm base &&
    git clone -q --bare "$root/deepsrc" "$root/deep.git" &&
    git -C "$nested" -c protocol.file.allow=always submodule add -q "$root/deep.git" deep >/dev/null 2>&1 &&
    git -C "$nested" config -f .gitmodules submodule.deep.url https://github.com/devantler-tech/platform.git &&
    git -C "$nested" add .gitmodules &&
    git -C "$nested" commit -qm "add deep" && git -C "$nested" push -q origin main &&
    git -C "$nested" worktree add -q -b claude/nsess "$nsess" main &&
    git -C "$nested" push -q origin claude/nsess &&
    git -C "$nsess" config submodule.deep.url "$root/deep.git" &&
    git -C "$nsess" -c protocol.file.allow=always submodule update --init -q deep >/dev/null 2>&1 &&
    mkdir -p "$nsess/deep/.claude/worktrees" &&
    git -C "$nsess/deep" worktree add -q -b claude/inner2 "$inner2" HEAD &&
    git -C "$nsess/deep" push -q origin claude/inner2; }; then
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  fi
  touch -t 202001010000 "$inner2" "$nsess"
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ ! -e "$inner2" ] &&
    grep -qx '### nested/.claude/worktrees/nsess/deep' <<<"$out" &&
    ls "$root/home/.claude/worktree-cleanup-manifests/"nested-nested-nsess-deep-*.tsv >/dev/null 2>&1; then
    ok "$name"
  else
    bad "$name" "rc=$rc inner2=$([ -e "$inner2" ] && echo present || echo gone) $out"
  fi
  rm -rf "$root"
}

t_nested_pass_keeps_uncommitted_work() {
  # A nested worktree holding uncommitted work is kept whatever its age, with no salvage
  # refs written (salvage is off for the nested pass), and its parent stays with it.
  local name="the nested pass keeps a nested worktree with uncommitted work, and its parent"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" out rc
  local inner="$sess/nested/.claude/worktrees/inner"
  if ! { echo edited >"$inner/g" && echo untracked >"$inner/u"; }; then
    bad "$name" "FIXTURE: dirty inner"
    rm -rf "$root"
    return
  fi
  find "$inner" -mindepth 1 -exec touch -h -t 202001010000 {} + 2>/dev/null
  touch -t 202001010000 "$inner" "$sess"
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ -d "$sess" ] &&
    [ "$(cat "$inner/g" 2>/dev/null)" = edited ] && [ "$(cat "$inner/u" 2>/dev/null)" = untracked ] &&
    [ -z "$(git -C "$sess/nested" for-each-ref refs/salvaged 2>/dev/null)" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc inner=$([ -d "$inner" ] && echo present || echo GONE) sess=$([ -d "$sess" ] && echo present || echo GONE) $out"
  fi
  rm -rf "$root"
}

t_nested_pass_honours_a_parent_ownership_claim() {
  # A parent session with an active ownership marker, or a malformed one, is owned even
  # when no process works inside it. Its nested worktree must stay, although it alone
  # would qualify: the repo's own sweep keeps the parent only after this pass has run.
  local marker state name root sess inner out rc
  for state in active malformed symlink; do
    name="the nested pass leaves a parent alone when its ownership claim is $state"
    root=$(make_root)
    add_session_with_nested "$root" pushed || {
      bad "$name" "FIXTURE"
      rm -rf "$root"
      continue
    }
    sess="$root/repo/.claude/worktrees/sess"
    inner="$sess/nested/.claude/worktrees/inner"
    marker="$sess/.claude-worktree-owner"
    if [ "$state" = active ]; then
      printf 'owner=other-session\ncreated_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$marker"
    elif [ "$state" = malformed ]; then
      printf 'owner=other-session\n' >"$marker"
    else
      ln -s "$root/no-such-marker" "$marker" # dangling: `-e` alone reads it as absent
    fi
    touch -t 202001010000 "$sess"
    out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && [ -d "$inner" ] && [ -d "$sess" ] &&
      grep -q "SKIP .claude/worktrees/sess ($state ownership claim\|SKIP .claude/worktrees/sess (ambiguous ownership claim" <<<"$out"; then
      ok "$name"
    else
      bad "$name" "rc=$rc inner=$([ -d "$inner" ] && echo present || echo GONE) $out"
    fi
    rm -rf "$root"
  done
}

t_nested_pass_refuses_symlinked_and_escaping_submodules() {
  # A listed submodule path that is a symlink, or that resolves outside its session
  # worktree, must never be swept: the repository behind it is not the session's own.
  # A sentinel repository outside the session holds an aged, pushed worktree the per-repo
  # sweep WOULD reap, so a sweep through either path would be visible as its removal.
  local name="the nested pass refuses a symlinked or escaping submodule path"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" ext="$root/ext"
  local sentinel="$root/ext/.claude/worktrees/extinner" out rc
  if ! { git init -q --bare "$root/ext.git" && git init -q -b main "$ext" &&
    echo e >"$ext/e" && git -C "$ext" add e &&
    git -C "$ext" -c user.email=t@t.t -c user.name=t commit -qm base &&
    git -C "$ext" remote add origin "$root/ext.git" && git -C "$ext" push -q origin main &&
    mkdir -p "$ext/.claude/worktrees" &&
    git -C "$ext" worktree add -q -b claude/extinner "$sentinel" main &&
    git -C "$ext" push -q origin claude/extinner &&
    ln -s "$ext" "$sess/link"; }; then
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  fi
  touch -t 202001010000 "$sentinel"
  git -C "$sess" config -f .gitmodules submodule.link.path link
  git -C "$sess" config -f .gitmodules submodule.link.url https://github.com/devantler-tech/ksail.git
  git -C "$sess" config -f .gitmodules submodule.escape.path ../../../../ext
  git -C "$sess" config -f .gitmodules submodule.escape.url https://github.com/devantler-tech/ksail.git
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ -d "$sentinel" ] &&
    [ "$(git -C "$ext" worktree list --porcelain | grep -c '^worktree ')" -eq 2 ] &&
    grep -q 'submodule path is a symlink — refusing to follow it' <<<"$out" &&
    grep -q 'escapes its session worktree' <<<"$out" &&
    ! grep -q '^### .*ext$' <<<"$out" &&
    ! ls "$root/home/.claude/worktree-cleanup-manifests/"*ext*.tsv >/dev/null 2>&1; then
    ok "$name"
  else
    bad "$name" "rc=$rc sentinel=$([ -d "$sentinel" ] && echo present || echo GONE) $out"
  fi
  rm -rf "$root"
}

t_sweeps_root_and_submodules() {
  local root
  root=$(make_root)
  local out
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" dry-run 24 2>&1)
  if grep -q 'REAP  .*spent-root' <<<"$out" &&
    grep -q 'REAP  .*spent-sub' <<<"$out"; then
    ok "sweeps the root AND every submodule from .gitmodules"
  else
    bad "sweeps the root AND every submodule from .gitmodules" "$out"
  fi
  rm -rf "$root"
}

t_rewrites_session_worktree_root() {
  # Invoked with a root INSIDE .claude/worktrees/, it must sweep the MAIN checkout —
  # otherwise a run launched from a session worktree only ever sees its own nested tree.
  local root
  root=$(make_root)
  local inner="$root/repo/.claude/worktrees/spent-root"
  local out
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$inner" \
    bash "$SUT" dry-run 24 2>&1)
  # NB: match the banner's trailing " ===" rather than anchoring with $ — the path is
  # not at end-of-line, so a $ anchor never matches even when the rewrite is correct.
  if grep -qF "root=$root/repo ===" <<<"$out"; then
    ok "rewrites a session-worktree root to the main checkout"
  else
    bad "rewrites a session-worktree root to the main checkout" \
      "$(printf '%s' "$out" | head -3)"
  fi
  rm -rf "$root"
}

t_skips_uninitialised_submodule() {
  # An UNINITIALISED submodule (no git metadata of its own) resolves up to the parent
  # repo and must be SKIPPED — never swept through that alias.
  #
  # It must NOT be reported as broken isolation. The two conditions have opposite
  # remedies: this one is benign and cleared by submodule-init.sh, whereas broken
  # isolation means live sessions are silently colliding in one physical tree. This
  # fixture builds the uninitialised case (it deletes the metadata outright), so
  # asserting the broken-isolation wording here is what let the two blur together.
  local root
  root=$(make_root)
  rm -rf "$root/repo/nested/.git" # now resolves up to the parent repo
  mkdir -p "$root/repo/nested/.claude/worktrees"
  local out
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" dry-run 24 2>&1)
  if grep -q 'SKIP .*nested .*not initialised' <<<"$out" &&
    grep -q 'submodule-init.sh' <<<"$out" &&
    ! grep -q 'nested .*broken isolation' <<<"$out"; then
    ok "SKIPs an uninitialised submodule and names it as such"
  else
    bad "SKIPs an uninitialised submodule and names it as such" "$out"
  fi
  rm -rf "$root"
}

t_skips_broken_isolation() {
  # GENUINELY broken worktree isolation: the submodule keeps git metadata of its own,
  # but a stray core.worktree resolves it back into the parent checkout. This is the
  # dangerous case — sweeping through that alias would operate on the wrong tree — and
  # until now nothing covered it, because the only test that claimed to deleted .git
  # instead and so exercised the uninitialised path.
  local root
  root=$(make_root)
  # Relocate the nested gitdir the way a real submodule stores it, then point
  # core.worktree at the PARENT so the toplevel resolves outside the submodule.
  mkdir -p "$root/repo/.git/modules"
  mv "$root/repo/nested/.git" "$root/repo/.git/modules/nested"
  printf 'gitdir: %s\n' "$root/repo/.git/modules/nested" >"$root/repo/nested/.git"
  git -C "$root/repo/.git/modules/nested" config core.worktree "$root/repo"
  mkdir -p "$root/repo/nested/.claude/worktrees"
  # Guard the fixture itself: it is only a broken-isolation case if the metadata is
  # still present AND the toplevel now resolves away from the submodule.
  local top
  top=$(git -C "$root/repo/nested" rev-parse --show-toplevel 2>/dev/null)
  if [ ! -e "$root/repo/nested/.git" ] || [ "$top" = "$root/repo/nested" ]; then
    bad "SKIPs a submodule with broken worktree isolation" \
      "fixture did not reproduce broken isolation (toplevel=$top)"
    rm -rf "$root"
    return
  fi
  local out
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" dry-run 24 2>&1)
  if grep -q 'SKIP .*nested .*broken isolation' <<<"$out" &&
    ! grep -q 'nested .*not initialised' <<<"$out"; then
    ok "SKIPs a submodule with broken worktree isolation"
  else
    bad "SKIPs a submodule with broken worktree isolation" "$out"
  fi
  rm -rf "$root"
}

t_inherited_git_environment_cannot_redirect_sweeps() {
  # The caller's Git state must not redirect either the orchestrator's first
  # repository probe or its per-repository cleanup into unrelated metadata.
  local root out rc foreign_head
  root=$(make_root)
  foreign_head=$(git --git-dir="$root/main.git" rev-parse refs/heads/main)
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    GIT_DIR="$root/main.git" GIT_WORK_TREE="$root/repo" \
    GIT_COMMON_DIR="$root/main.git" GIT_INDEX_FILE="$root/foreign-index" \
    GIT_OBJECT_DIRECTORY="$root/main.git/objects" \
    GIT_ALTERNATE_OBJECT_DIRECTORIES="$root/sub.git/objects" \
    GIT_PREFIX=inherited/ GIT_NAMESPACE=inherited GIT_CEILING_DIRECTORIES="$root/repo" \
    bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] &&
    [ ! -e "$root/repo/.claude/worktrees/spent-root" ] &&
    [ ! -e "$root/repo/nested/.claude/worktrees/spent-sub" ] &&
    [ ! -e "$root/foreign-index" ] &&
    [ "$(git --git-dir="$root/main.git" rev-parse refs/heads/main)" = "$foreign_head" ]; then
    ok "inherited Git state cannot redirect root or child cleanup"
  else
    bad "inherited Git state cannot redirect root or child cleanup" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_nested_pass_validates_repository_identity() {
  # #4303: Codex supplies the monorepo's shared worktree root to every child.
  # Without a root-identity check BEFORE enumeration, an empty or aliased child
  # walks the parent's registrations even though the later ordinary sweep skips it.
  local state root shim real_git out rc expected enumerated
  for state in uninitialised aliased unreadable initialised; do
    root=$(make_root)
    case "$state" in
    uninitialised) rm -rf "$root/repo/nested/.git" ;;
    aliased) git -C "$root/repo/nested" config core.worktree "$root/repo" ;;
    unreadable)
      rm -rf "$root/repo/nested/.git"
      printf 'gitdir: %s\n' "$root/missing-gitdir" >"$root/repo/nested/.git"
      ;;
    esac
    mkdir -p "$root/repo/.codex/worktrees"
    shim="$root/git-shim"
    mkdir -p "$shim"
    real_git=$(command -v git)
    # Observe the dangerous boundary, but retain real Git's enumeration and all
    # production eligibility/identity checks instead of stubbing their verdicts.
    cat >"$shim/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = -C ] && [ "\${2:-}" = '$root/repo/nested' ] \\
   && [ "\${3:-}" = worktree ] && [ "\${4:-}" = list ]; then
  printf 'enumerated\n' >> '$root/child-enumeration'
fi
exec '$real_git' "\$@"
EOF
    chmod +x "$shim/git"
    out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
      bash "$SUT" dry-run 24 --lane codex 2>&1)
    rc=$?
    expected=0
    enumerated=no
    [ "$state" != unreadable ] || expected=2
    [ "$state" != initialised ] || enumerated=yes
    if [ "$rc" -eq "$expected" ] &&
      { if [ "$enumerated" = yes ]; then
        [ -s "$root/child-enumeration" ]
      else [ ! -e "$root/child-enumeration" ]; fi; }; then
      ok "nested pass checks $state repository identity before enumeration"
    else
      bad "nested pass checks $state repository identity before enumeration" \
        "rc=$rc expected=$expected enumeration=$([ -e "$root/child-enumeration" ] && echo yes || echo no) $out"
    fi
    rm -rf "$root"
  done
}

t_nested_pass_validates_session_submodule_identity() {
  # The same identity boundary applies before listing a session's child repo,
  # not only before entering the shared Codex root for a main-checkout child.
  local root sess child shim real_git out rc
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "nested child identity" "FIXTURE"
    rm -rf "$root"
    return
  }
  sess="$root/repo/.claude/worktrees/sess"
  child="$sess/nested"
  git -C "$child" config core.worktree "$sess"
  shim="$root/git-shim"
  mkdir -p "$shim"
  real_git=$(command -v git)
  cat >"$shim/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = -C ] && [ "\${2:-}" = '$child' ] \\
   && [ "\${3:-}" = worktree ] && [ "\${4:-}" = list ]; then
  printf 'enumerated\n' >> '$root/child-enumeration'
fi
exec '$real_git' "\$@"
EOF
  chmod +x "$shim/git"
  out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" dry-run 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ ! -e "$root/child-enumeration" ] &&
    grep -q 'nested .*broken isolation' <<<"$out" &&
    [ -d "$child/.claude/worktrees/inner" ]; then
    ok "nested pass skips an aliased session submodule before enumeration"
  else
    bad "nested pass skips an aliased session submodule before enumeration" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_aborts_and_exits_nonzero_on_sweep_failure() {
  # An infrastructure failure in one repo must stop the run and surface a nonzero exit,
  # not be swallowed by the `| tail` pipeline and the trailing success banner.
  local root
  root=$(make_root)
  local shim="$root/shim"
  mkdir -p "$shim"
  printf '#!/usr/bin/env bash\nexit 1\n' >"$shim/lsof" # force the fail-closed abort
  chmod +x "$shim/lsof"
  local out rc
  out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" dry-run 24 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q 'ABORTING' <<<"$out"; then
    ok "aborts and exits nonzero when a sweep fails"
  else
    bad "aborts and exits nonzero when a sweep fails" "rc=$rc $(printf '%s' "$out" | tail -3)"
  fi
  rm -rf "$root"
}

t_per_repo_manifest_isolation() {
  local root
  root=$(make_root)
  HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 >/dev/null 2>&1
  local n
  n=$(find "$root/home/.claude/worktree-cleanup-manifests" -maxdepth 1 -name '*.tsv' 2>/dev/null | wc -l | tr -d ' ')
  if [ "${n:-0}" -ge 2 ]; then
    ok "writes a separate manifest per repository"
  else
    bad "writes a separate manifest per repository" \
      "manifests=$n $(ls -1 "$root/home/.claude/worktree-cleanup-manifests/" 2>&1)"
  fi
  rm -rf "$root"
}

t_rejects_bad_mode() {
  local root
  root=$(make_root)
  HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" alpply 24 >/dev/null 2>&1
  local rc=$?
  if [ "$rc" -ne 0 ] && [ -d "$root/repo/.claude/worktrees/spent-root" ]; then
    ok "rejects an invalid MODE without deleting anything"
  else
    bad "rejects an invalid MODE without deleting anything" "rc=$rc"
  fi
  rm -rf "$root"
}

t_validates_args_even_with_no_worktree_dirs() {
  # With no .claude/worktrees/ anywhere, every per-repo call returns before validating,
  # so a malformed launcher invocation used to print "done" and exit 0.
  local root
  root=$(make_root)
  rm -rf "$root/repo/.claude/worktrees" "$root/repo/nested/.claude/worktrees"
  local out rc
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" alpply 24 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && grep -qi 'invalid MODE' <<<"$out"; then
    ok "validates MODE even when no repository has a worktree dir"
  else
    bad "validates MODE even when no repository has a worktree dir" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_passes_salvage_age_and_validates_it() {
  # The scheduled launcher passes only MODE and min_age, so the wrapper's own default is
  # what turns salvage on for the real sweep (#2831). A malformed value must stop the run.
  local root
  root=$(make_root)
  local out rc out_bad rc_bad
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 2>&1)
  rc=$?
  out_bad=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 2w 2>&1)
  rc_bad=$?
  if [ "$rc" -eq 0 ] && grep -q 'salvage_age=336h' <<<"$out" &&
    [ "$rc_bad" -eq 2 ] && grep -q 'salvage_age_hours must be a non-negative integer' <<<"$out_bad"; then
    ok "defaults salvage_age to 336h and rejects a malformed value"
  else
    bad "defaults salvage_age to 336h and rejects a malformed value" "rc=$rc rc_bad=$rc_bad $out $out_bad"
  fi
  rm -rf "$root"
}

t_aborts_on_malformed_gitmodules() {
  # Both the --get-regexp and the --list probe fail on a malformed file, producing no
  # output; testing only the probe's emptiness read that as "no submodules" and
  # silently degraded the sweep to the root repo.
  local root
  root=$(make_root)
  printf '[submodule "broken"\n\tpath =\n' >"$root/repo/.gitmodules"
  local out rc
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q 'ABORTING' <<<"$out"; then
    ok "aborts on a malformed .gitmodules instead of sweeping only the root"
  else
    bad "aborts on a malformed .gitmodules instead of sweeping only the root" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_skips_a_gitmodules_entry_that_is_not_a_gitlink() {
  # Containment is not sufficient: a stale or malformed .gitmodules entry can name an
  # ordinary nested repository INSIDE the root, which is not a portfolio submodule and
  # must never be swept destructively.
  local root
  root=$(make_root)
  git -C "$root/repo" rm -q --cached nested >/dev/null 2>&1 # drop the gitlink, keep the dir
  git -C "$root/repo" commit -qm "de-register nested" >/dev/null 2>&1
  local out
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" apply 24 2>&1)
  # Assert the SAFETY PROPERTY, not one reason string: de-registering the gitlink can be
  # caught either by the exact-path check (index entry resolves to nothing) or by the
  # mode check. Both are correct SKIPs; what must hold is that the nested repository is
  # left alone while the root is still swept.
  if grep -q '### SKIP nested' <<<"$out" &&
    [ -d "$root/repo/nested/.claude/worktrees/spent-sub" ] &&
    grep -q 'REAPED .*spent-root' <<<"$out"; then
    ok "SKIPs a .gitmodules entry that is not a real gitlink"
  else
    bad "SKIPs a .gitmodules entry that is not a real gitlink" \
      "sub_present=$([ -d "$root/repo/nested/.claude/worktrees/spent-sub" ] && echo yes || echo NO) $out"
  fi
  rm -rf "$root"
}

t_gitlink_validation_uses_a_literal_pathspec() {
  # A .gitmodules path containing pathspec metacharacters must not validate against a
  # DIFFERENT index entry: `nested[12]` matches the real `nested` gitlink under wildcard
  # magic, which would let an ordinary nested repository be swept.
  local root
  root=$(make_root)
  # Point .gitmodules at a metacharacter path that glob-matches the real gitlink, and
  # make that literal path a real (non-submodule) repository with a spent worktree.
  printf '[submodule "x"]\n\tpath = nested[12]\n\turl = %s\n' https://github.com/devantler-tech/ksail.git \
    >>"$root/repo/.gitmodules"
  git init -q -b main "$root/repo/nested[12]"
  git -C "$root/repo/nested[12]" config user.email t@t.t
  git -C "$root/repo/nested[12]" config user.name t
  echo z >"$root/repo/nested[12]/z"
  git -C "$root/repo/nested[12]" add z
  git -C "$root/repo/nested[12]" commit -qm base
  git -C "$root/repo/nested[12]" remote add origin "$root/sub.git"
  git -C "$root/repo/nested[12]" fetch -q origin 2>/dev/null || true
  mkdir -p "$root/repo/nested[12]/.claude/worktrees"
  git -C "$root/repo/nested[12]" worktree add -q -b claude/victim \
    "$root/repo/nested[12]/.claude/worktrees/victim" main 2>/dev/null
  echo "only copy" >"$root/repo/nested[12]/.claude/worktrees/victim/precious.txt"
  touch -t 202001010000 "$root/repo/nested[12]/.claude/worktrees/victim"
  local out
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" apply 24 2>&1)
  if [ -f "$root/repo/nested[12]/.claude/worktrees/victim/precious.txt" ] &&
    grep -q 'SKIP nested\[12\]' <<<"$out"; then
    ok "gitlink validation uses a literal pathspec (metacharacter path is SKIPped)"
  else
    bad "gitlink validation uses a literal pathspec (metacharacter path is SKIPped)" \
      "victim=$([ -f "$root/repo/nested[12]/.claude/worktrees/victim/precious.txt" ] && echo present || echo GONE) $out"
  fi
  rm -rf "$root"
}

# --- lanes (#3676) ----------------------------------------------------------------
# Maintainer direction 2026-09-29: "Claude runs should clean up claude, and Codex runs
# should clean up codex." Each lane sweeps its own roots and NEVER another lane's.

# add_codex_wts <root> — one spent Codex worktree in each codex root: the monorepo's
# .codex/worktrees, the submodule's, a SUBMODULE's worktree kept in the monorepo's (where
# Codex runs put them), and the Codex app's dir (<id>/<repo>, under the fake HOME the tests
# pass).
add_codex_wts() {
  local root=$1 spec repo path branch
  for spec in "repo|$root/repo/.codex/worktrees/codex-root|codex/root" \
    "repo/nested|$root/repo/nested/.codex/worktrees/codex-sub|codex/sub" \
    "repo/nested|$root/repo/.codex/worktrees/codex-sub-in-root|codex/sub-in-root" \
    "repo|$root/home/.codex/worktrees/ab12/repo|codex/app"; do
    IFS='|' read -r repo path branch <<<"$spec"
    mkdir -p "$(dirname "$path")"
    git -C "$root/$repo" worktree add -q -b "$branch" "$path" main || return 1
    git -C "$root/$repo" push -q origin "$branch" || return 1
    touch -t 202001010000 "$path"
  done
}

t_claude_lane_leaves_codex_roots_untouched() {
  local name="the claude lane (the default) sweeps no codex root"
  local root
  root=$(make_root)
  add_codex_wts "$root" || {
    bad "$name" "FIXTURE: codex worktree add failed"
    rm -rf "$root"
    return
  }
  local out rc
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && grep -q 'lane=claude' <<<"$out" &&
    grep -q 'REAPED .*spent-root' <<<"$out" && grep -q 'REAPED .*spent-sub' <<<"$out" &&
    [ -d "$root/repo/.codex/worktrees/codex-root" ] &&
    [ -d "$root/repo/nested/.codex/worktrees/codex-sub" ] &&
    [ -d "$root/repo/.codex/worktrees/codex-sub-in-root" ] &&
    [ -d "$root/home/.codex/worktrees/ab12/repo" ] &&
    ! grep -q 'codex-root\|codex-sub\|ab12/repo' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc $out"
  fi
  rm -rf "$root"
}

# give_inner_its_own_pushed_commit <sess> — a commit on `inner` that no other worktree in the
# fixture sits on, so a refs/reaped ref for it can only come from reaping `inner`.
give_inner_its_own_pushed_commit() {
  local inner="$1/nested/.claude/worktrees/inner"
  echo own >"$inner/own" && git -C "$inner" add own && git -C "$inner" commit -qm "inner only" &&
    git -C "$inner" push -q origin claude/inner && touch -t 202001010000 "$inner" "$1"
}

make_root_with_pushed_inner() {
  local root
  root=$(make_root) || return
  if add_session_with_nested "$root" pushed &&
    give_inner_its_own_pushed_commit "$root/repo/.claude/worktrees/sess"; then
    printf '%s\n' "$root"
  else
    rm -rf "$root"
    return 1
  fi
}

t_nested_pass_hands_off_recovery_refs() {
  # The per-repo sweep writes refs/reaped/<sha> before each removal. A nested pass writes it
  # into the session's own submodule repository, which the root sweep then deletes with the
  # parent, so the nested pass must copy those refs into the checkout's copy of the submodule
  # and verify them before the parent may go.
  local name="the nested pass hands its recovery refs to the checkout's submodule before the parent goes"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" sha out rc
  give_inner_its_own_pushed_commit "$sess" || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  sha=$(git -C "$sess/nested/.claude/worktrees/inner" rev-parse HEAD)
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ ! -e "$sess" ] &&
    [ "$(git -C "$root/repo/nested" rev-parse -q --verify "refs/reaped/$sha" 2>/dev/null)" = "$sha" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc sess=$([ -e "$sess" ] && echo present || echo gone) ref=$(git -C "$root/repo/nested" rev-parse -q --verify "refs/reaped/$sha" 2>&1)
$out"
  fi
  rm -rf "$root"
}

t_codex_lane_leaves_claude_roots_untouched() {
  local name="the codex lane sweeps every codex root and no claude root"
  local root
  root=$(make_root)
  add_codex_wts "$root" || {
    bad "$name" "FIXTURE: codex worktree add failed"
    rm -rf "$root"
    return
  }
  local out rc
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane codex 2>&1)
  rc=$?
  # apply prints only each repository's summary tail, so the removals are asserted on disk.
  if [ "$rc" -eq 0 ] && grep -q 'lane=codex' <<<"$out" &&
    [ ! -e "$root/repo/.codex/worktrees/codex-root" ] &&
    [ ! -e "$root/repo/nested/.codex/worktrees/codex-sub" ] &&
    [ ! -e "$root/repo/.codex/worktrees/codex-sub-in-root" ] &&
    [ ! -e "$root/home/.codex/worktrees/ab12/repo" ] &&
    [ -d "$root/repo/.claude/worktrees/spent-root" ] &&
    [ -d "$root/repo/nested/.claude/worktrees/spent-sub" ] &&
    ! grep -q 'spent-root\|spent-sub' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_nested_pass_retains_parent_until_handoff() {
  # With no durable copy of the submodule to hand the refs to, the parent must be KEPT (the
  # refs would die with it) and the run must exit non-zero. Once the checkout's copy exists,
  # a later run completes the handoff and only then reaps the parent.
  local name="the parent is retained while its nested recovery refs cannot be handed off, then reaped"
  local root
  root=$(make_root_with_pushed_inner) || {
    bad "$name" "FIXTURE"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" sha out rc out2 rc2 kept
  sha=$(git -C "$sess/nested/.claude/worktrees/inner" rev-parse HEAD)
  mv "$root/repo/nested" "$root/nested.aside"
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  kept=NO
  if [ -d "$sess" ] && [ ! -e "$sess/nested/.claude/worktrees/inner" ] &&
    [ "$(git -C "$sess/nested" rev-parse -q --verify "refs/reaped/$sha" 2>/dev/null)" = "$sha" ]; then
    kept=yes
  fi
  mv "$root/nested.aside" "$root/repo/nested"
  out2=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc2=$?
  if [ "$rc" -eq 2 ] && [ "$kept" = yes ] && grep -q '^### RETAIN .claude/worktrees/sess' <<<"$out" &&
    grep -q 'mode=apply reaped=1 kept=1 ' <<<"$out" &&
    [ "$rc2" -eq 0 ] && [ ! -e "$sess" ] &&
    [ "$(git -C "$root/repo/nested" rev-parse -q --verify "refs/reaped/$sha" 2>/dev/null)" = "$sha" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc kept=$kept rc2=$rc2 sess=$([ -e "$sess" ] && echo present || echo gone)
$out
---
$out2"
  fi
  rm -rf "$root"
}

# move_nested_submodule <root> — the main checkout moves its submodule from nested to
# moved/nested, while every session worktree keeps the old layout.
move_nested_submodule() {
  local repo="$1/repo" sha
  sha=$(git -C "$repo/nested" rev-parse HEAD) && mkdir "$repo/moved" &&
    mv "$repo/nested" "$repo/moved/nested" &&
    git -C "$repo" config -f .gitmodules submodule.nested.path moved/nested &&
    git -C "$repo" update-index --force-remove nested &&
    git -C "$repo" update-index --add --cacheinfo "160000,$sha,moved/nested" &&
    git -C "$repo" add .gitmodules && git -C "$repo" commit -qm "move the submodule"
}

t_handoff_follows_a_moved_submodule() {
  # The main checkout has the same repository under another path (#4303). The refs must arrive
  # there, whatever sits at the old path, and only then may the parent go.
  local name="recovery refs are handed to a submodule the main checkout has since moved"
  local root
  root=$(make_root_with_pushed_inner) || {
    bad "$name" "FIXTURE"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" sha out rc
  sha=$(git -C "$sess/nested/.claude/worktrees/inner" rev-parse HEAD)
  if ! move_nested_submodule "$root" || ! git init -q "$root/repo/nested"; then
    bad "$name" "FIXTURE: move"
    rm -rf "$root"
    return
  fi
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ ! -e "$sess" ] &&
    [ "$(git -C "$root/repo/moved/nested" rev-parse -q --verify "refs/reaped/$sha" 2>/dev/null)" = "$sha" ] &&
    [ -z "$(git -C "$root/repo/nested" for-each-ref refs/reaped 2>/dev/null)" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc sess=$([ -e "$sess" ] && echo present || echo gone)
$out"
  fi
  rm -rf "$root"
}

t_handoff_refuses_an_ambiguous_move() {
  # Two submodules of the main checkout name the same repository, so neither is known to be the
  # moved one. The parent stays and the run is not green, also when a stray repository sits at
  # the old path.
  local name="a moved submodule with two possible destinations keeps the parent"
  local root
  root=$(make_root_with_pushed_inner) || {
    bad "$name" "FIXTURE"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" out rc
  if ! move_nested_submodule "$root" ||
    ! git -C "$root/repo" config -f .gitmodules submodule.twin.path twin ||
    ! git -C "$root/repo" config -f .gitmodules submodule.twin.url ssh://git@github.com/devantler-tech/ksail.git ||
    ! git init -q "$root/repo/nested"; then
    bad "$name" "FIXTURE: move"
    rm -rf "$root"
    return
  fi
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  if [ "$rc" -eq 2 ] && [ -d "$sess" ] && grep -q '^### RETAIN .claude/worktrees/sess' <<<"$out" &&
    grep -q 'more than one submodule of' <<<"$out" &&
    [ -z "$(git -C "$root/repo/nested" for-each-ref refs/reaped 2>/dev/null)" ] &&
    [ -z "$(git -C "$root/repo/moved/nested" for-each-ref refs/reaped 2>/dev/null)" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc sess=$([ -e "$sess" ] && echo present || echo gone)
$out"
  fi
  rm -rf "$root"
}

t_handoff_refuses_another_repository() {
  # Whatever leads to the destination, a repository with another origin must not receive the
  # refs: it may be a leftover folder, and the parent would be deleted after it.
  local name="recovery refs are never handed to a repository with another origin"
  local root variant
  for variant in listed unlisted suffix; do
    root=$(make_root_with_pushed_inner) || {
      bad "$name" "FIXTURE"
      return
    }
    local sess="$root/repo/.claude/worktrees/sess" out rc origin
    # Its own spent worktree would leave the same ref here when it is swept.
    git -C "$root/repo/nested" worktree remove --force .claude/worktrees/spent-sub
    if [ "$variant" = listed ]; then
      git -C "$root/repo/nested" remote set-url origin "$root/main.git"
    elif [ "$variant" = suffix ]; then
      # On disk, a name with and without .git can be two repositories.
      origin=$(git -C "$root/repo/nested" remote get-url origin)
      case "$origin" in *.git) origin=${origin%.git} ;; *) origin=$origin.git ;; esac
      git -C "$root/repo/nested" remote set-url origin "$origin"
    else
      git -C "$root/repo" config -f .gitmodules submodule.nested.url https://github.com/devantler-tech/platform.git
      git -C "$root/repo/nested" remote remove origin
    fi
    out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
    rc=$?
    if [ "$rc" -ne 2 ] || [ ! -d "$sess" ] || ! grep -q 'does not have the same origin' <<<"$out" ||
      [ -n "$(git -C "$root/repo/nested" for-each-ref refs/reaped/ 2>/dev/null)" ]; then
      bad "$name" "$variant rc=$rc sess=$([ -e "$sess" ] && echo present || echo gone)
$out"
      rm -rf "$root"
      return
    fi
    rm -rf "$root"
  done
  ok "$name"
}

t_unjudged_worktrees_do_not_stop_the_other_repositories() {
  # The root sweep finishes but keeps a worktree it cannot judge, which is exit 2. The submodule
  # must still be swept and the run must still exit 2 (#4303). Without the summary line the same
  # exit means the sweep died part-way, which stops the run as before.
  local name="worktrees a finished sweep could not judge do not stop the other repositories"
  local root dir f message
  root=$(make_root)
  # The real sweep's own words, so rewording them there fails here.
  message=$(sed -n "s/^  printf '\\(worktree-cleanup: UNKNOWN — could not read a submodule repository .*\\)\\\\n'.*/\\1/p" "$(dirname "$SUT")/worktree-cleanup.sh")
  dir="$root/tools/.claude/scripts"
  mkdir -p "$dir"
  for f in "$(dirname "$SUT")"/*; do ln -s "$f" "$dir/"; done
  ln -s "$(cd "$(dirname "$SUT")/../.." && pwd)/AGENTS.md" "$root/tools/AGENTS.md"
  rm "$dir/worktree-cleanup.sh"
  cat >"$dir/worktree-cleanup.sh" <<STUB
#!/usr/bin/env bash
if [ "\$1" = "$root/repo" ]; then
  [ -n "\${STUB_DIED:-}" ] || echo 'worktree-cleanup: mode=apply reaped=0 kept=1 stuck=0 salvaged=0 freed=0 MB'
  echo "$message"
  exit 2
fi
exec bash "$(dirname "$SUT")/worktree-cleanup.sh" "\$@"
STUB
  chmod +x "$dir/worktree-cleanup.sh"
  local sub="$root/repo/nested/.claude/worktrees/spent-sub" out rc died rc_died kept_died
  died=$(STUB_DIED=1 HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$dir/worktree-cleanup-all.sh" apply 24 2>&1)
  rc_died=$?
  kept_died=$([ -d "$sub" ] && echo yes || echo NO)
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$dir/worktree-cleanup-all.sh" apply 24 2>&1)
  rc=$?
  if [ -n "$message" ] && [ "$rc_died" -eq 2 ] && [ "$kept_died" = yes ] && grep -q 'ABORTING' <<<"$died" &&
    [ "$rc" -eq 2 ] && [ ! -e "$sub" ] && ! grep -q 'ABORTING' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc_died=$rc_died kept_died=$kept_died rc=$rc sub=$([ -e "$sub" ] && echo present || echo gone)
$died
---
$out"
  fi
  rm -rf "$root"
}

t_lane_manifests_never_share_a_file() {
  local name="each lane records its removals in its own manifests"
  local root
  root=$(make_root)
  add_codex_wts "$root" || {
    bad "$name" "FIXTURE: codex worktree add failed"
    rm -rf "$root"
    return
  }
  HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane codex >/dev/null 2>&1
  HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane claude >/dev/null 2>&1
  local dir="$root/home/.claude/worktree-cleanup-manifests" claude_rows codex_rows
  local claude_paths codex_paths
  claude_rows=$(cat "$dir"/*.tsv 2>/dev/null)
  codex_rows=$(cat "$dir"/codex/*.tsv 2>/dev/null)
  # Every row of a lane's manifests names a path in that lane's roots, and each lane has rows.
  # The paths are captured first: piping `cut` into a negated `grep -qv` lets a SIGPIPE'd
  # writer fail the pipeline, which the `!` would read as "no stray row".
  claude_paths=$(cut -f1 <<<"$claude_rows")
  codex_paths=$(cut -f1 <<<"$codex_rows")
  if [ -n "$claude_rows" ] && [ -n "$codex_rows" ] &&
    ! grep -qv '/\.claude/worktrees/' <<<"$claude_paths" &&
    ! grep -qv '/\.codex/worktrees/' <<<"$codex_paths"; then
    ok "$name"
  else
    bad "$name" "claude=[$claude_rows] codex=[$codex_rows]"
  fi
  rm -rf "$root"
}

t_codex_lane_from_a_codex_app_worktree_sweeps_the_main_checkout() {
  # A Codex run starts in its own worktree, which the Codex app keeps OUTSIDE the main
  # checkout, so the .claude/worktrees path rewrite cannot find the main checkout. HOME points
  # elsewhere, so the app root can only come from WORKTREE_CLEANUP_CODEX_APP_ROOT; and
  # --lane= leads the positionals.
  local name="run from a Codex app worktree, the codex lane sweeps the main checkout"
  local root
  root=$(make_root)
  add_codex_wts "$root" || {
    bad "$name" "FIXTURE: codex worktree add failed"
    rm -rf "$root"
    return
  }
  local out rc
  out=$(HOME="$root/otherhome" WORKTREE_CLEANUP_CODEX_APP_ROOT="$root/home/.codex/worktrees" \
    WORKTREE_CLEANUP_ROOT="$root/home/.codex/worktrees/ab12/repo" \
    bash "$SUT" --lane=codex dry-run 24 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && grep -qF "root=$root/repo ===" <<<"$out" &&
    grep -q 'REAP  *codex-root ' <<<"$out" && grep -q 'REAP  *ab12/repo ' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_codex_lane_sweeps_worktrees_nested_in_its_sessions() {
  # #3713: a Codex run that works in a submodule gets its per-run worktree beneath that
  # submodule inside its Codex session worktree, exactly as a Claude run does. The codex lane
  # must reach it in each of its session roots — the checkout's .codex/worktrees and the Codex
  # app's dir — and the same run must then reap the freed parent, which it kept forever before.
  local where name root sess header label dry dry_kept out rc dir
  for where in checkout app; do
    name="the codex lane reaps a worktree nested in a Codex session's submodule, then its parent ($where)"
    root=$(make_root)
    if [ "$where" = checkout ]; then
      sess="$root/repo/.codex/worktrees/sess"
      header='.codex/worktrees/sess/nested'
      label='nested-sess-nested'
    else
      sess="$root/home/.codex/worktrees/ab12/repo"
      header="$sess/nested"
      label="nested-$(printf '%s' "${root#/}" | tr '/' '-')-home-ab12-repo-nested"
    fi
    add_session_with_nested "$root" pushed codex "$sess" || {
      bad "$name" "FIXTURE"
      rm -rf "$root"
      continue
    }
    dry=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 --lane codex 2>&1)
    [ -d "$sess/nested/.claude/worktrees/inner" ] && dry_kept=yes || dry_kept=NO
    out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane codex 2>&1)
    rc=$?
    dir="$root/home/.claude/worktree-cleanup-manifests"
    if grep -qxF "### $header" <<<"$dry" && grep -q 'REAP  .*inner' <<<"$dry" &&
      [ "$dry_kept" = yes ] && [ "$rc" -eq 0 ] &&
      [ ! -e "$sess/nested/.claude/worktrees/inner" ] && [ ! -e "$sess" ] &&
      ls "$dir/codex/$label-"*.tsv >/dev/null 2>&1 &&
      ! ls "$dir"/nested-*.tsv >/dev/null 2>&1; then
      ok "$name"
    else
      bad "$name" "rc=$rc dry_kept=$dry_kept inner=$([ -e "$sess/nested/.claude/worktrees/inner" ] && echo present || echo gone) sess=$([ -e "$sess" ] && echo present || echo gone) manifests=$(find "$dir" -name '*.tsv' 2>&1 | tr '\n' ' ')
$dry
---
$out"
    fi
    rm -rf "$root"
  done
}

t_codex_nested_pass_leaves_a_live_session_alone() {
  # The same protection the claude lane gives its sessions: a Codex session a live process
  # works in keeps its nested worktrees, even when they alone would qualify.
  local name="the codex lane leaves the nested worktrees of a live Codex session alone"
  local root
  root=$(make_root)
  add_session_with_nested "$root" pushed codex || {
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  }
  local sess="$root/repo/.codex/worktrees/sess" pid out rc
  (cd "$sess" && exec sleep 120) &
  pid=$!
  sleep 1
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane codex 2>&1)
  rc=$?
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  if [ "$rc" -eq 0 ] && [ -d "$sess/nested/.claude/worktrees/inner" ] && [ -d "$sess" ] &&
    grep -q 'SKIP .codex/worktrees/sess (a live process works inside it' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc inner=$([ -d "$sess/nested/.claude/worktrees/inner" ] && echo present || echo GONE) $out"
  fi
  rm -rf "$root"
}

t_nested_passes_never_cross_lanes() {
  # A Claude session and a Codex session, each with a spent nested worktree. Each lane's nested
  # pass enters only its own sessions, so each lane's run leaves the other's pair untouched.
  local name="each lane's nested pass reaps its own sessions' nested worktrees and never the other's"
  local root
  root=$(make_root)
  if ! add_session_with_nested "$root" pushed claude || ! add_session_with_nested "$root" pushed codex; then
    bad "$name" "FIXTURE"
    rm -rf "$root"
    return
  fi
  local cs="$root/repo/.claude/worktrees/sess" xs="$root/repo/.codex/worktrees/sess"
  local out1 rc1 out2 rc2 after_claude
  out1=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane claude 2>&1)
  rc1=$?
  after_claude=NO
  if [ ! -e "$cs" ] && [ -d "$xs/nested/.claude/worktrees/inner" ] && [ -d "$xs" ]; then
    after_claude=yes
  fi
  out2=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane codex 2>&1)
  rc2=$?
  if [ "$rc1" -eq 0 ] && [ "$after_claude" = yes ] && [ "$rc2" -eq 0 ] && [ ! -e "$xs" ] &&
    ! grep -q '\.codex/worktrees' <<<"$out1" && ! grep -q '\.claude/worktrees/sess' <<<"$out2"; then
    ok "$name"
  else
    bad "$name" "rc1=$rc1 after_claude=$after_claude rc2=$rc2 xs=$([ -e "$xs" ] && echo present || echo gone)
$out1
---
$out2"
  fi
  rm -rf "$root"
}

t_claude_lane_judges_submodule_worktrees_in_the_monorepo_root() {
  # #4922: a submodule's worktree sitting directly in the MONOREPO's .claude/worktrees is not in
  # the monorepo's worktree list, so the root pass can only keep it as a stray. The submodule's
  # own pass over that root judges it with every gate: a clean, pushed one is reaped; dirty,
  # unpushed, in-use and another lane's are kept with their reason; a real stray stays a stray.
  local name="the claude lane judges a submodule's worktrees in the monorepo root with every gate"
  local root
  root=$(make_root)
  local wts="$root/repo/.claude/worktrees" n spec branch pid out rc dry dry_rc
  for spec in sub-spent:claude/sub-spent sub-dirty:claude/sub-dirty sub-unpushed:claude/sub-unpushed \
    sub-live:claude/sub-live sub-other-lane:codex/sub-other-lane; do
    n=${spec%%:*}
    branch=${spec#*:}
    if ! git -C "$root/repo/nested" worktree add -q -b "$branch" "$wts/$n" main ||
      ! git -C "$root/repo/nested" push -q origin "$branch"; then
      bad "$name" "FIXTURE: worktree add $n"
      rm -rf "$root"
      return
    fi
  done
  echo edited >>"$wts/sub-dirty/g"
  # shellcheck disable=SC2015 # Any failed step must report a broken fixture.
  echo local >"$wts/sub-unpushed/h" && git -C "$wts/sub-unpushed" add h &&
    git -C "$wts/sub-unpushed" commit -qm "local only" ||
    {
      bad "$name" "FIXTURE: unpushed commit"
      rm -rf "$root"
      return
    }
  mkdir -p "$wts/stray"
  touch -t 202001010000 "$wts"/sub-* "$wts/stray"
  (cd "$wts/sub-live" && exec sleep 120) &
  pid=$!
  sleep 1
  dry=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 0 2>&1)
  dry_rc=$?
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 0 2>&1)
  rc=$?
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  if [ "$dry_rc" -eq 0 ] && [ "$rc" -eq 0 ] &&
    grep -q "### nested  \[$wts\]" <<<"$dry" &&
    grep -q '^REAP .*sub-spent' <<<"$dry" &&
    grep -q 'KEEP .*sub-dirty.*uncommitted change' <<<"$dry" &&
    grep -q 'KEEP .*sub-unpushed.*unpushed commit' <<<"$dry" &&
    grep -q 'KEEP .*sub-live.*live process CWD' <<<"$dry" &&
    grep -q 'KEEP .*sub-other-lane.*outside the claude/ namespace' <<<"$dry" &&
    grep -q 'KEEP .*stray.*not a registered worktree' <<<"$dry" &&
    [ ! -e "$wts/sub-spent" ] && [ -d "$wts/sub-dirty" ] && [ -d "$wts/sub-unpushed" ] &&
    [ -d "$wts/sub-live" ] && [ -d "$wts/sub-other-lane" ] && [ -d "$wts/stray" ] &&
    [ ! -e "$wts/spent-root" ] && [ ! -e "$root/repo/nested/.claude/worktrees/spent-sub" ] &&
    [ "$(git -C "$wts/sub-unpushed" log -1 --format=%s 2>/dev/null)" = "local only" ] &&
    grep -qx 'edited' <(tail -1 "$wts/sub-dirty/g"); then
    ok "$name"
  else
    bad "$name" "dry_rc=$dry_rc rc=$rc
$dry
--- apply
$out"
  fi
  rm -rf "$root"
}

t_claude_lane_skips_a_submodule_with_no_worktree_in_the_monorepo_root() {
  # The extra pass runs only when the submodule registers a worktree in the monorepo root, so
  # an ordinary sweep's output gains no section, and the root pass still keeps its strays.
  local name="the claude lane adds no monorepo-root pass for a submodule with no worktree there"
  local root
  root=$(make_root)
  mkdir -p "$root/repo/.claude/worktrees/stray"
  local out rc
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" dry-run 24 0 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && ! grep -q "### nested  \[" <<<"$out" &&
    grep -q 'KEEP .*stray.*not a registered worktree' <<<"$out" &&
    grep -q '^REAP .*spent-sub' <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc $out"
  fi
  rm -rf "$root"
}

t_rejects_a_bad_lane_or_extra_argument() {
  local name="an unknown lane, a missing lane value or an extra argument stops the run"
  local root
  root=$(make_root)
  local o1 r1 o2 r2 o3 r3
  o1=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane cursor 2>&1)
  r1=$?
  o2=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 --lane 2>&1)
  r2=$?
  o3=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 336 codex 2>&1)
  r3=$?
  if [ "$r1" -eq 2 ] && grep -q "invalid --lane 'cursor'" <<<"$o1" &&
    [ "$r2" -eq 2 ] && grep -q -- '--lane needs a value' <<<"$o2" &&
    [ "$r3" -eq 2 ] && grep -q "unexpected argument 'codex'" <<<"$o3" &&
    [ -d "$root/repo/.claude/worktrees/spent-root" ]; then
    ok "$name"
  else
    bad "$name" "r1=$r1 r2=$r2 r3=$r3 :: $o1 :: $o2 :: $o3"
  fi
  rm -rf "$root"
}

t_nested_failure_before_handoff_retains_parent() {
  # Refs left by an earlier run whose handoff failed are handed off on a later run. If that
  # later run's nested pass fails before reaching the handoff — here a transient lsof failure
  # that the repo's own sweep, reading lsof again moments later, does not share — the parent
  # must still be kept: that sweep would otherwise delete the only copy of the refs.
  local name="a nested failure before the handoff still retains the parent holding recovery refs"
  local root
  root=$(make_root_with_pushed_inner) || {
    bad "$name" "FIXTURE"
    return
  }
  local sess="$root/repo/.claude/worktrees/sess" sha out rc out2 rc2 shim="$root/shim"
  sha=$(git -C "$sess/nested/.claude/worktrees/inner" rev-parse HEAD)
  mv "$root/repo/nested" "$root/nested.aside"
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" apply 24 2>&1)
  rc=$?
  mv "$root/nested.aside" "$root/repo/nested"
  mkdir -p "$shim"
  # Fail only the FIRST lsof call (the nested pass's); every later call is the real one.
  cat >"$shim/lsof" <<EOF
#!/usr/bin/env bash
count=\$(cat '$root/lsof-count' 2>/dev/null || echo 0)
printf '%s\n' "\$((count + 1))" > '$root/lsof-count'
[ "\$count" -eq 0 ] && exit 1
exec '$(command -v lsof)' "\$@"
EOF
  chmod +x "$shim/lsof"
  out2=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
    bash "$SUT" apply 24 2>&1)
  rc2=$?
  if [ "$rc" -eq 2 ] && [ "$rc2" -eq 2 ] && [ -d "$sess" ] &&
    grep -q 'cannot read live process CWDs (lsof)' <<<"$out2" &&
    grep -q 'nested recovery refs not yet handed off' <<<"$out2" &&
    [ "$(git -C "$sess/nested" rev-parse -q --verify "refs/reaped/$sha" 2>/dev/null)" = "$sha" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc rc2=$rc2 sess=$([ -e "$sess" ] && echo present || echo gone)
$out
---
$out2"
  fi
  rm -rf "$root"
}

t_excluded_submodule_is_never_probed() {
  # #3723: a real gitlink and a populated checkout do not grant portfolio membership.
  # Removing the eligibility check must expose a Git probe in BOTH modes and lanes.
  local mode lane root shim real_git out rc url=${1:-https://github.com/fixture-excluded/fixture.git}
  for mode in dry-run apply; do
    for lane in claude codex; do
      root=$(make_root)
      add_codex_wts "$root" || {
        bad "excluded submodule fixture" "FIXTURE"
        rm -rf "$root"
        return
      }
      git -C "$root/repo" config -f .gitmodules submodule.nested.url \
        "$url"
      shim="$root/git-shim"
      mkdir -p "$shim"
      real_git=$(command -v git)
      cat >"$shim/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = -C ] && [ "\${2:-}" = '$root/repo/nested' ]; then
  printf 'excluded repository probe\\n' >> '$root/forbidden-probes'
  exit 99
fi
exec '$real_git' "\$@"
EOF
      chmod +x "$shim/git"
      out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
        bash "$SUT" "$mode" 24 --lane "$lane" 2>&1)
      rc=$?
      if [ "$rc" -eq 0 ] && [ ! -e "$root/forbidden-probes" ] &&
        [ -d "$root/repo/nested/.claude/worktrees/spent-sub" ] &&
        [ -d "$root/repo/nested/.codex/worktrees/codex-sub" ]; then
        ok "excluded submodule is never probed ($mode, $lane)"
      else
        bad "excluded submodule is never probed ($mode, $lane)" \
          "rc=$rc forbidden=$([ -e "$root/forbidden-probes" ] && echo yes || echo no) $out"
      fi
      rm -rf "$root"
    done
  done
}

t_declared_only_excluded_submodule_is_swept() {
  # #3828: the monorepo always DECLARES out-of-portfolio submodules, so keeping a session
  # worktree on the declaration alone kept every one of them and the root sweep reaped
  # nothing. Only something that exists in the worktree keeps it: an entry in the submodule's
  # directory, or a repository stored for it in the worktree's own git directory.
  #   absent — declared, directory empty, nothing stored: swept like any other worktree
  #   stray  — the directory holds an entry that is not a checkout: kept, never opened
  #   stored — the directory is empty but a repository is stored for it: kept
  local presence=$1 mode lane root sess shim out rc real_git gitdir want
  for mode in dry-run apply; do
    for lane in claude codex; do
      root=$(make_root)
      sess="$root/repo/.$lane/worktrees/sess"
      git -C "$root/repo" worktree add -q -b "$lane/sess" "$sess" main || {
        bad "declared-only fixture" "FIXTURE"
        rm -rf "$root"
        return
      }
      git -C "$sess" config -f .gitmodules submodule.nested.url https://github.com/fixture-excluded/fixture.git
      # shellcheck disable=SC2015 # Any failed step must report a broken fixture.
      git -C "$sess" add .gitmodules && git -C "$sess" commit -qm "exclude nested" &&
        git -C "$sess" push -q origin "$lane/sess" || {
        bad "declared-only fixture" "FIXTURE"
        rm -rf "$root"
        return
      }
      mkdir -p "$sess/nested"
      gitdir=$(git -C "$sess" rev-parse --absolute-git-dir)
      case "$presence" in
      stray) echo x >"$sess/nested/stray" ;;
      stored) mkdir -p "$gitdir/modules/nested" ;;
      esac
      touch -t 202001010000 "$sess"
      shim="$root/git-shim"
      mkdir -p "$shim"
      real_git=$(command -v git)
      cat >"$shim/git" <<SHIM
#!/usr/bin/env bash
if [ "\${1:-}" = -C ]; then
  case "\${2:-}" in '$sess/nested'|'$sess/nested/'*)
    printf 'child probe\n' >> '$root/forbidden-probes'; exit 99 ;;
  esac
fi
exec '$real_git' "\$@"
SHIM
      chmod +x "$shim/git"
      out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
        bash "$SUT" "$mode" 24 --lane "$lane" 2>&1)
      rc=$?
      if [ "$presence" = absent ]; then
        # dry-run reports the reap and removes nothing; apply removes it.
        if [ "$mode" = apply ]; then
          [ ! -d "$sess" ] && want=yes || want=no
        else grep -q 'REAP  .*sess' <<<"$out" && [ -d "$sess" ] && want=yes || want=no; fi
        grep -q 'not checked out here' <<<"$out" || want=no
      else
        [ -d "$sess" ] && ! grep -q 'REAP  .*sess' <<<"$out" && want=yes || want=no
      fi
      if [ "$rc" -eq 0 ] && [ "$want" = yes ] && [ ! -e "$root/forbidden-probes" ]; then
        ok "declared out-of-portfolio submodule, $presence ($mode, $lane)"
      else
        bad "declared out-of-portfolio submodule, $presence ($mode, $lane)" \
          "rc=$rc forbidden=$([ -e "$root/forbidden-probes" ] && echo yes || echo no) $out"
      fi
      rm -rf "$root"
    done
  done
}

t_excluded_nested_submodule_retains_parent() {
  local mode lane root sess shim out rc real_git metadata=${1:-excluded} expected=0
  [ "$metadata" != missing ] || expected=2
  for mode in dry-run apply; do
    for lane in claude codex; do
      root=$(make_root)
      add_session_with_nested "$root" pushed "$lane" || {
        bad "excluded nested fixture" "FIXTURE"
        rm -rf "$root"
        return
      }
      sess="$root/repo/.$lane/worktrees/sess"
      if [ "$metadata" = missing ]; then
        git -C "$sess" rm -q -- .gitmodules
      else
        git -C "$sess" config -f .gitmodules submodule.nested.url https://github.com/fixture-excluded/fixture.git
        git -C "$sess" add .gitmodules
      fi
      git -C "$sess" commit -qm "exclude nested"
      git -C "$sess" push -q origin "$lane/sess"
      touch -t 202001010000 "$sess"
      shim="$root/git-shim"
      mkdir -p "$shim"
      real_git=$(command -v git)
      cat >"$shim/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = -C ]; then
  case "\${2:-}" in '$sess/nested'|'$sess/nested/'*)
    printf 'child probe\n' >> '$root/forbidden-probes'; exit 99 ;;
  esac
  if [ "\${2:-}" = '$sess' ]; then
    case "\${3:-}" in status|submodule)
      printf 'recursive parent probe\n' >> '$root/forbidden-probes'; exit 99 ;;
    esac
  fi
fi
exec '$real_git' "\$@"
EOF
      chmod +x "$shim/git"
      out=$(PATH="$shim:$PATH" HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" \
        bash "$SUT" "$mode" 24 --lane "$lane" 2>&1)
      rc=$?
      if [ "$rc" -eq "$expected" ] && [ ! -e "$root/forbidden-probes" ] &&
        [ -d "$sess/nested/.claude/worktrees/inner" ]; then
        ok "$metadata nested repository retains its parent without probes ($mode, $lane)"
      else
        bad "$metadata nested repository retains its parent without probes ($mode, $lane)" "rc=$rc $out"
      fi
      rm -rf "$root"
    done
  done
}

t_unknown_submodule_eligibility_fails_closed() {
  local mode root out rc
  for mode in dry-run apply; do
    root=$(make_root)
    git -C "$root/repo" config -f .gitmodules --unset submodule.nested.url
    out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" bash "$SUT" "$mode" 24 2>&1)
    rc=$?
    if [ "$rc" -eq 2 ] && [ -d "$root/repo/nested/.claude/worktrees/spent-sub" ] &&
      grep -q 'unknown submodule eligibility' <<<"$out"; then
      ok "unknown eligibility fails closed ($mode)"
    else bad "unknown eligibility fails closed ($mode)" "rc=$rc $out"; fi
    rm -rf "$root"
  done
}

# claim_sweep_stub <dir> <exit-for-ksail> — a stand-in for agent-claim-sweep.sh that records each
# call (its arguments and the origin of the empty repository it was handed) and prints the same
# summary shape. Every repository reads one kept and one removed tip; ksail can be made to fail.
claim_sweep_stub() {
  local dir=$1 ksail_rc=$2
  mkdir -p "$dir"
  cat >"$dir/sweep" <<STUB
#!/usr/bin/env bash
repo='' repo_dir='' apply=no
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --repo) repo=\$2; shift 2 ;;
    --repo-dir) repo_dir=\$2; shift 2 ;;
    --apply) apply=yes; shift ;;
    *) echo "unexpected \$1" >&2; exit 2 ;;
  esac
done
printf '%s %s %s %s\n' "\$repo" "\$apply" "\$(git -C "\$repo_dir" remote get-url origin 2>&1)" \
  "\$(git -C "\$repo_dir" rev-parse --verify -q HEAD >/dev/null && echo has-commits || echo empty)" \
  >>"$dir/calls"
echo "KEEP 1 open"
if [ "\$repo" = devantler-tech/ksail ] && [ "$ksail_rc" != 0 ]; then
  echo "UNKNOWN 2 issue read failed"
  echo "agent-claim-sweep: repo=\$repo mode=apply kept=1 removed=0 raced=0 failed=0 unknown=1"
  exit $ksail_rc
fi
echo "REMOVE 3 closed 0123456789012345678901234567890123456789"
echo "agent-claim-sweep: repo=\$repo mode=apply kept=1 removed=1 raced=0 failed=0 unknown=0"
STUB
  chmod +x "$dir/sweep"
}

t_claim_sweep_runs_for_every_portfolio_repository() {
  # #3590: leaked agent-claim/* tips piled up because nothing ran the sweep. The claude lane runs
  # it after the worktree sweep, once per Portfolio-map repository, against an empty repository
  # whose origin names it, then waits out its minimum interval.
  local name="the claude lane sweeps claim tips in every portfolio repository, then waits a day"
  local root
  root=$(make_root)
  claim_sweep_stub "$root/stub" 0
  local out rc again calls repos
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" WORKTREE_CLEANUP_CLAIM_SWEEP="$root/stub/sweep" \
    bash "$SUT" apply 24 2>&1)
  rc=$?
  again=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" WORKTREE_CLEANUP_CLAIM_SWEEP="$root/stub/sweep" \
    bash "$SUT" apply 24 2>&1)
  calls=$(wc -l <"$root/stub/calls" 2>/dev/null | tr -d ' ')
  repos=$(sed -n 's/^claims mode=apply repos=\([0-9]*\) .*/\1/p' <<<"$out")
  if [ "$rc" -eq 0 ] && [ -n "$repos" ] && [ "$repos" -gt 1 ] && [ "$calls" = "$repos" ] &&
    grep -qx "devantler-tech/monorepo yes https://github.com/devantler-tech/monorepo.git empty" "$root/stub/calls" &&
    grep -qx "devantler-tech/ksail yes https://github.com/devantler-tech/ksail.git empty" "$root/stub/calls" &&
    [ "$(grep -c ' yes ' "$root/stub/calls")" = "$calls" ] &&
    grep -qx "claims mode=apply repos=$repos kept=$repos removed=$repos raced=0 failed=0 unknown=0" <<<"$out" &&
    grep -q '^REMOVE 3 closed' <<<"$out" && ! grep -q '^KEEP 1 open' <<<"$out" &&
    [ -s "$root/home/.claude/agent-claim-sweep-apply.last" ] &&
    [ ! -e "$root/home/.claude/agent-claim-sweep-apply.attempt" ] &&
    grep -q '^claims skipped: last complete apply sweep 0h ago (minimum 20h)$' <<<"$again" &&
    [ "$(wc -l <"$root/stub/calls" | tr -d ' ')" = "$calls" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc repos=$repos calls=$calls
$out
--- second run
$again"
  fi
  rm -rf "$root"
}

t_claim_sweep_failure_is_visible_and_never_blocks() {
  # A failed or UNKNOWN claim sweep must not stop the worktree sweep it runs beside, and must not
  # read as a clean run: its lines are printed, the script exits 2, and the clock is not restarted.
  local name="a failed claim sweep is reported, exits 2, leaves the worktree sweep done, then backs off"
  local root
  root=$(make_root)
  claim_sweep_stub "$root/stub" 2
  local out rc again rc_again calls
  out=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" WORKTREE_CLEANUP_CLAIM_SWEEP="$root/stub/sweep" \
    bash "$SUT" apply 24 2>&1)
  rc=$?
  calls=$(wc -l <"$root/stub/calls" 2>/dev/null | tr -d ' ')
  # The next run inside the retry interval reads nothing and says why.
  again=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" WORKTREE_CLEANUP_CLAIM_SWEEP="$root/stub/sweep" \
    bash "$SUT" apply 24 2>&1)
  rc_again=$?
  if [ "$rc" -eq 2 ] && [ ! -e "$root/repo/.claude/worktrees/spent-root" ] &&
    [ "$rc_again" -eq 2 ] && [ "$(wc -l <"$root/stub/calls" | tr -d ' ')" = "$calls" ] &&
    grep -q '^claims skipped: the last apply attempt 0h ago did not finish cleanly; retrying after 3h$' <<<"$again" &&
    [ -s "$root/home/.claude/agent-claim-sweep-apply.attempt" ] &&
    grep -q '^UNKNOWN 2 issue read failed$' <<<"$out" &&
    grep -q '^claims mode=apply repos=[0-9]* kept=[0-9]* removed=[0-9]* raced=0 failed=0 unknown=1$' <<<"$out" &&
    grep -q 'the claim-tip sweep did not finish cleanly' <<<"$out" &&
    grep -q '^=== done' <<<"$out" &&
    [ ! -e "$root/home/.claude/agent-claim-sweep-apply.last" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc spent-root=$([ -e "$root/repo/.claude/worktrees/spent-root" ] && echo present || echo gone)
$out"
  fi
  rm -rf "$root"
}

t_claim_sweep_dry_run_and_codex_lane() {
  # dry-run must never pass --apply, the codex lane never runs the sweep (the claude lane owns it),
  # and an executable that is not there is UNKNOWN rather than a silent skip.
  local name="dry-run sweeps without --apply; codex never sweeps claims; a missing sweep is UNKNOWN"
  local root
  root=$(make_root)
  claim_sweep_stub "$root/stub" 0
  local dry codex missing rc_missing
  dry=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" WORKTREE_CLEANUP_CLAIM_SWEEP="$root/stub/sweep" \
    bash "$SUT" dry-run 24 2>&1)
  codex=$(HOME="$root/home" WORKTREE_CLEANUP_ROOT="$root/repo" WORKTREE_CLEANUP_CLAIM_SWEEP="$root/stub/sweep" \
    bash "$SUT" dry-run 24 --lane codex 2>&1)
  missing=$(HOME="$root/home2" WORKTREE_CLEANUP_ROOT="$root/repo" WORKTREE_CLEANUP_CLAIM_SWEEP="$root/stub/absent" \
    bash "$SUT" dry-run 24 2>&1)
  rc_missing=$?
  if [ -s "$root/stub/calls" ] && ! grep -q ' yes ' "$root/stub/calls" &&
    grep -q '^claims mode=dry-run repos=' <<<"$dry" &&
    grep -q '^(dry-run: removed counts tips that WOULD be removed)$' <<<"$dry" &&
    [ -s "$root/home/.claude/agent-claim-sweep-dry-run.last" ] &&
    [ ! -e "$root/home/.claude/agent-claim-sweep-apply.last" ] &&
    ! grep -q 'claim tips' <<<"$codex" &&
    [ "$rc_missing" -eq 2 ] && grep -q '^claims UNKNOWN: the claim sweep .* is not executable$' <<<"$missing"; then
    ok "$name"
  else
    bad "$name" "rc_missing=$rc_missing
$dry
--- codex
$codex
--- missing
$missing"
  fi
  rm -rf "$root"
}

case_invocations() {
  cat <<'ORCHESTRATOR_CALLS'
t_excluded_submodule_is_never_probed
t_excluded_submodule_is_never_probed https://github.com/devantler-tech/fixture-unmapped.git
t_excluded_submodule_is_never_probed https://github.com/devantler-tech/reusable-workflows.git
t_excluded_nested_submodule_retains_parent
t_excluded_nested_submodule_retains_parent missing
t_declared_only_excluded_submodule_is_swept absent
t_declared_only_excluded_submodule_is_swept stray
t_declared_only_excluded_submodule_is_swept stored
t_unknown_submodule_eligibility_fails_closed
t_sweeps_root_and_submodules
t_rewrites_session_worktree_root
t_skips_uninitialised_submodule
t_skips_broken_isolation
t_inherited_git_environment_cannot_redirect_sweeps
t_nested_pass_validates_repository_identity
t_nested_pass_validates_session_submodule_identity
t_aborts_and_exits_nonzero_on_sweep_failure
t_per_repo_manifest_isolation
t_validates_args_even_with_no_worktree_dirs
t_passes_salvage_age_and_validates_it
t_aborts_on_malformed_gitmodules
t_skips_a_gitmodules_entry_that_is_not_a_gitlink
t_gitlink_validation_uses_a_literal_pathspec
t_sweeps_worktrees_nested_in_session_submodules
t_nested_sweep_never_salvages
t_nested_failure_does_not_block_the_root_sweep
t_nested_listing_failure_exits_non_zero
t_nested_pass_leaves_a_live_session_alone
t_nested_pass_refreshes_liveness_before_sweep
t_nested_pass_covers_submodule_session_worktrees
t_nested_resolution_failure_continues
t_nested_pass_skips_an_emptied_worktree_dir
t_nested_pass_keeps_uncommitted_work
t_nested_pass_honours_a_parent_ownership_claim
t_nested_pass_refuses_symlinked_and_escaping_submodules
t_nested_pass_hands_off_recovery_refs
t_nested_pass_retains_parent_until_handoff
t_handoff_follows_a_moved_submodule
t_handoff_refuses_an_ambiguous_move
t_handoff_refuses_another_repository
t_unjudged_worktrees_do_not_stop_the_other_repositories
t_nested_failure_before_handoff_retains_parent
t_rejects_bad_mode
t_claude_lane_leaves_codex_roots_untouched
t_codex_lane_leaves_claude_roots_untouched
t_lane_manifests_never_share_a_file
t_codex_lane_from_a_codex_app_worktree_sweeps_the_main_checkout
t_codex_lane_sweeps_worktrees_nested_in_its_sessions
t_codex_nested_pass_leaves_a_live_session_alone
t_nested_passes_never_cross_lanes
t_rejects_a_bad_lane_or_extra_argument
t_claude_lane_judges_submodule_worktrees_in_the_monorepo_root
t_claude_lane_skips_a_submodule_with_no_worktree_in_the_monorepo_root
t_claim_sweep_runs_for_every_portfolio_repository
t_claim_sweep_failure_is_visible_and_never_blocks
t_claim_sweep_dry_run_and_codex_lane
ORCHESTRATOR_CALLS
}
invocations="$(case_invocations)"
registry="$(printf '%s\n' "$invocations" | awk '!seen[$1]++ {print $1}')"
listed="$(printf '%s\n' "$registry" | LC_ALL=C sort)"
declared="$(declare -F | awk '{print $NF}' | sed -n '/^t_[a-zA-Z0-9_]*$/p' | LC_ALL=C sort)"
registry_failure() {
  echo 'worktree-cleanup-all.test: case invocation registry differs from complete declared cases and variants' >&2
  exit 2
}
# Fifty-one groups cover fifty-six invocations. Together with
# unique calls and the exact allowed arguments below, the census also proves
# that no parameter variant was silently dropped, repeated or substituted.
[ "$(printf '%s\n' "$invocations" | wc -l | tr -d ' ')" -eq 56 ] || registry_failure
[ "$invocations" = "$(printf '%s\n' "$invocations" | awk '{print $1 (NF > 1 ? " " $2 : "")}')" ] || registry_failure
[ -z "$(printf '%s\n' "$invocations" | LC_ALL=C sort | uniq -d)" ] || registry_failure
[ "$listed" = "$declared" ] || registry_failure
while read -r invocation_name invocation_argument invocation_extra; do
  [ -z "$invocation_extra" ] || registry_failure
  case "$invocation_name" in
  t_excluded_submodule_is_never_probed)
    case "$invocation_argument" in
    '' | https://github.com/devantler-tech/fixture-unmapped.git | https://github.com/devantler-tech/reusable-workflows.git) ;;
    *) registry_failure ;;
    esac
    ;;
  t_excluded_nested_submodule_retains_parent)
    case "$invocation_argument" in '' | missing) ;; *) registry_failure ;; esac
    ;;
  t_declared_only_excluded_submodule_is_swept)
    case "$invocation_argument" in absent | stray | stored) ;; *) registry_failure ;; esac
    ;;
  *) [ -z "$invocation_argument" ] || registry_failure ;;
  esac
done <<<"$invocations"
if [ "$1" = --list-cases ]; then
  printf '%s\n' "$registry"
  orchestrator_test_finished=1
  exit 0
fi
requested="$(cat "$2")" || exit 2
[ -n "$requested" ] || {
  echo 'worktree-cleanup-all.test: empty assignment' >&2
  exit 2
}
[ ! -e "$3" ] && [ ! -L "$3" ] || {
  echo 'worktree-cleanup-all.test: receipt already exists' >&2
  exit 2
}
[ -z "$(printf '%s\n' "$requested" | LC_ALL=C sort | uniq -d)" ] || {
  echo 'worktree-cleanup-all.test: duplicate assigned case' >&2
  exit 2
}
while IFS= read -r orchestrator_case; do
  grep -qxF -- "$orchestrator_case" <<<"$registry" || {
    echo 'worktree-cleanup-all.test: unknown assigned case' >&2
    exit 2
  }
done <<<"$requested"
: >"$3" || exit 2
printf 'worktree-cleanup-all.sh partition contract tests\n'
while IFS= read -r orchestrator_case; do
  while read -r invocation_name invocation_argument; do
    [ "$invocation_name" = "$orchestrator_case" ] || continue
    if [ -n "$invocation_argument" ]; then
      "$invocation_name" "$invocation_argument"
    else
      "$invocation_name"
    fi
  done <<<"$invocations"
  printf '%s\n' "$orchestrator_case" >>"$3" || exit 2
done <<<"$requested"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
orchestrator_test_finished=1
[ "$fail" -eq 0 ]
