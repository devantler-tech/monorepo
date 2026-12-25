#!/usr/bin/env bash
# test-inputs: .claude/scripts/branch-cleanup.sh .claude/scripts/worktree-add.sh
# test-inputs: .claude/scripts/worktree-claim.sh .claude/scripts/worktree-remove.sh
# test-inputs: .github/workflows/ci.yaml
#
# Self-test for branch-op-lock.sh + worktree-add.sh (monorepo#2209).
#
# Proves the shared lock actually serialises a harness checkout against a
# concurrent local-deletion critical section — the race `git branch -D` and
# `git update-ref -d` cannot close alone. Also covers stale-lock recovery and
# fail-closed timeout.
#
# Fixtures are throwaway git repos in a temp dir — no real checkout touched.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lock_tool="$script_dir/branch-op-lock.sh"
wt_add="$script_dir/worktree-add.sh"

tmp="$(mktemp -d)"
test_run_finished=0
# bash 3.2 can report a set -e abort inside an EXIT trap as exit 0, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_test_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${test_run_finished}" != 1 ]; then
    echo "branch-op-lock.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_test_exit EXIT

failures=0
pass() { printf 'ok   — %s\n' "$1"; }
fail() {
  printf 'FAIL — %s\n' "$1"
  failures=$((failures + 1))
}

check() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then pass "$desc"; else
    fail "$desc (expected '$expected', got '$actual')"
  fi
}

# shellcheck source=branch-op-lock.sh
source "$lock_tool"

# ---------------------------------------------------------------------------
# Fixture: a tiny git repo with one commit and a side branch.
# ---------------------------------------------------------------------------
repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.email "test@example.com"
git -C "$repo" config user.name "branch-op-lock test"
echo seed >"$repo/README"
git -C "$repo" add README
git -C "$repo" commit -q -m seed
git -C "$repo" branch claude/spent-fixture-2209

lockdir=$(branch_op_lock_dir "$repo")

# ---------------------------------------------------------------------------
# Acquire + release round-trip in the SAME shell (token stays in-process).
# ---------------------------------------------------------------------------
token=$(branch_op_lock_acquire "$repo" 5)
check "acquire exits 0 / returns token" "1" "$([[ -n "$token" ]] && echo 1 || echo 0)"
check "lock dir exists while held" "1" "$([[ -d "$lockdir" ]] && echo 1 || echo 0)"
check "release exits 0" "0" "$(
  branch_op_lock_release "$repo" "$token" >/dev/null 2>&1
  echo $?
)"
check "lock dir gone after release" "0" "$([[ -d "$lockdir" ]] && echo 1 || echo 0)"

# ---------------------------------------------------------------------------
# Stale-lock recovery: dead-pid + same-host metadata is reaped.
# ---------------------------------------------------------------------------
mkdir -p "$lockdir"
printf '999999\n' >"$lockdir/pid"
printf 'dead-token\n' >"$lockdir/token"
printf '%s\n' "$(uname -n)" >"$lockdir/host"
printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$lockdir/acquired_at"
printf '%s\n' "$(date -u +%s)" >"$lockdir/acquired_epoch"
token=$(branch_op_lock_acquire "$repo" 5)
check "stale dead-pid lock is acquired" "1" "$([[ -n "$token" ]] && echo 1 || echo 0)"
branch_op_lock_release "$repo" "$token" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# Fail-closed timeout: a LIVE holder (background process that stays up) blocks.
# ---------------------------------------------------------------------------
holder_token_file="$tmp/holder_token"
(
  # Keep this process alive so kill -0 sees a live holder.
  t=$(branch_op_lock_acquire "$repo" 5)
  printf '%s\n' "$t" >"$holder_token_file"
  sleep 5
  branch_op_lock_release "$repo" "$t" >/dev/null 2>&1 || true
) &
holder_pid=$!
# Wait until the holder has the lock.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [[ -f "$holder_token_file" && -d "$lockdir" ]] && break
  sleep 0.2
done
rc=0
branch_op_lock_acquire "$repo" 2 >/dev/null 2>&1 || rc=$?
check "live holder causes acquire timeout (exit 1)" "1" "$rc"
wait "$holder_pid" || true
# Ensure clean for next test.
[[ -d "$lockdir" ]] && _branch_op_lock_clear_dir "$lockdir" || true

# ---------------------------------------------------------------------------
# Concurrent regression: cleanup critical section vs worktree-add.
# While a holder owns the lock (simulating local deletion), worktree-add must
# NOT finish until release. Timestamps prove no overlap.
# ---------------------------------------------------------------------------
wt_path="$tmp/wt-concurrent"

(
  t=$(branch_op_lock_acquire "$repo" 5)
  date -u +%s >"$tmp/cleanup_hold_start"
  sleep 3
  date -u +%s >"$tmp/cleanup_hold_end"
  branch_op_lock_release "$repo" "$t"
) &
cleaner_pid=$!

# Wait until cleaner holds the lock.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [[ -d "$lockdir" ]] && break
  sleep 0.2
done

add_rc=0
# EXPORTED: the bound is enforced in the `bash "$wt_add"` CHILD below, which a plain assignment
# never reaches — the child would fall back to the 120s default and this case would assert nothing.
export BRANCH_OP_LOCK_TIMEOUT_SEC=10
date -u +%s >"$tmp/add_attempt_start"
bash "$wt_add" "$repo" "$wt_path" claude/spent-fixture-2209 >/dev/null 2>&1 || add_rc=$?
date -u +%s >"$tmp/add_done"
wait "$cleaner_pid" || true

check "worktree-add eventually succeeds under contention" "0" "$add_rc"
check "worktree exists after serialised add" "1" "$([[ -d "$wt_path" ]] && echo 1 || echo 0)"

hold_end=$(cat "$tmp/cleanup_hold_end")
add_done=$(cat "$tmp/add_done")
if ((add_done >= hold_end)); then
  pass "worktree-add finished only after cleanup released the lock"
else
  fail "worktree-add finished ($add_done) before cleanup release ($hold_end) — overlap"
fi

bash "$script_dir/worktree-remove.sh" "$repo" "$wt_path" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# run subcommand wraps an arbitrary command.
# ---------------------------------------------------------------------------
check "run wraps true" "0" \
  "$(
    bash "$lock_tool" run "$repo" --timeout-sec 5 -- true >/dev/null 2>&1
    echo $?
  )"
check "run propagates failure" "7" \
  "$(
    bash "$lock_tool" run "$repo" --timeout-sec 5 -- bash -c 'exit 7' >/dev/null 2>&1
    echo $?
  )"
check "lock not left behind after run" "0" "$([[ -d "$lockdir" ]] && echo 1 || echo 0)"

# ---------------------------------------------------------------------------
# CLI release requires --token (cross-process ownership).
# ---------------------------------------------------------------------------
cli_token=$(bash "$lock_tool" acquire "$repo" --timeout-sec 5)
# Immediate CLI acquire exits → dead pid; that is stale. Re-acquire via age would
# also work, but here we release with the printed token while simulating a
# still-held lock by rewriting pid to our live shell before release.
printf '%s\n' "$$" >"$lockdir/pid"
check "CLI release with token exits 0" "0" \
  "$(
    bash "$lock_tool" release "$repo" --token "$cli_token" >/dev/null 2>&1
    echo $?
  )"

# ---------------------------------------------------------------------------
# Codex P1/P2 findings (t1139): staleness must not reap a LIVE or a HALF-WRITTEN
# lock, a detached CLI lock must survive its own exit, and `run` must not hide a
# failed release. Each case drives `_branch_op_lock_is_stale` directly so it
# tests the predicate rather than a wrapper's incidental behaviour.
# ---------------------------------------------------------------------------
stale_repo="$tmp/stale-repo"
mkdir -p "$stale_repo"
git -C "$stale_repo" init -q -b main
git -C "$stale_repo" config user.email "test@example.com"
git -C "$stale_repo" config user.name "Test"
git -C "$stale_repo" commit -q --allow-empty -m init
stale_lockdir=$(branch_op_lock_dir "$stale_repo")

# (1) A LIVE same-host supervised holder whose recorded start time still matches is never stale, even
#     far past the TTL.
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir"
printf '%s\n' "$$" >"$stale_lockdir/pid"
printf '%s\n' "$(uname -n)" >"$stale_lockdir/host"
printf '%s\n' "supervised" >"$stale_lockdir/pid_mode"
printf '%s\n' "$(_branch_op_lock_pid_start "$$")" >"$stale_lockdir/pid_start"
printf '%s\n' "$(($(date -u +%s) - 99999))" >"$stale_lockdir/acquired_epoch"
check "live same-host supervised holder is NOT stale past TTL" "1" \
  "$(
    _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (1a) PID REUSE (monorepo#2867): the recorded PID is alive but now belongs to a DIFFERENT process, so
#      its start time no longer matches the holder's. `kill -0` alone kept this lock forever.
printf '%s\n' "Thu Jan  1 00:00:00 1970" >"$stale_lockdir/pid_start"
check "a live but RECYCLED pid (start-time mismatch) IS stale" "0" \
  "$(
    _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (1b) No recorded start time (a lock written by the script before this field existed): the holder is
#      live, and a live holder's critical section may legitimately outlast the TTL, so it is kept
#      whatever its age. Reclaiming it would put two holders in one critical section; keeping it costs
#      at most a transitional wait on a recycled PID, which has a documented manual recovery.
rm -f "$stale_lockdir/pid_start"
check "live pid with NO recorded start time is NOT stale past TTL" "1" \
  "$(
    _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (1b'') The recorded start time exists but THIS reading fails (a transient `ps` failure). Unproven is
#       not recycled, so the live holder is kept past the TTL rather than reaped.
printf '%s\n' "$(_branch_op_lock_pid_start "$$")" >"$stale_lockdir/pid_start"
check "live pid whose start time cannot be read now is NOT stale past TTL" "1" \
  "$(
    _branch_op_lock_pid_start() { return 1; }
    _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (1b') The recorded start time must not depend on the reader's timezone. `ps -o lstart=` prints local
#       time, so a holder that recorded under one TZ and a waiter judging under another would see two
#       different strings for the SAME live process and reclaim an actively held lock.
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir"
printf '%s\n' "$$" >"$stale_lockdir/pid"
printf '%s\n' "$(uname -n)" >"$stale_lockdir/host"
printf '%s\n' "supervised" >"$stale_lockdir/pid_mode"
printf '%s\n' "$(TZ=UTC _branch_op_lock_pid_start "$$")" >"$stale_lockdir/pid_start"
printf '%s\n' "$(($(date -u +%s) - 99999))" >"$stale_lockdir/acquired_epoch"
check "a live holder recorded under TZ=UTC is NOT stale when judged under another TZ" "1" \
  "$(
    TZ=America/New_York _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"
check "…nor when the holder recorded under another TZ and the waiter judges under UTC" "1" \
  "$(
    printf '%s\n' "$(TZ=Asia/Tokyo _branch_op_lock_pid_start "$$")" >"$stale_lockdir/pid_start"
    TZ=UTC _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (1c) A real supervised acquisition records the holder's start time, so (1) is the path it takes.
rm -rf "$stale_lockdir"
start_token=$(branch_op_lock_acquire "$stale_repo" 5 600)
check "supervised acquire records the holder start time" "$(_branch_op_lock_pid_start "$$")" \
  "$(cat "$stale_lockdir/pid_start" 2>/dev/null || echo MISSING)"
branch_op_lock_release "$stale_repo" "$start_token" >/dev/null 2>&1 || true

# (2) A DEAD same-host supervised holder still IS stale — the recovery path must survive fix (1).
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir"
dead_pid=$(bash -c 'echo $$') # exited before we read it
printf '%s\n' "$dead_pid" >"$stale_lockdir/pid"
printf '%s\n' "$(uname -n)" >"$stale_lockdir/host"
printf '%s\n' "supervised" >"$stale_lockdir/pid_mode"
printf '%s\n' "$(date -u +%s)" >"$stale_lockdir/acquired_epoch"
check "dead same-host supervised holder IS stale" "0" \
  "$(
    _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (3) A DETACHED lock is not reaped for a dead pid — the CLI `acquire` process exits by design.
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir"
printf '%s\n' "$dead_pid" >"$stale_lockdir/pid"
printf '%s\n' "$(uname -n)" >"$stale_lockdir/host"
printf '%s\n' "detached" >"$stale_lockdir/pid_mode"
printf '%s\n' "$(date -u +%s)" >"$stale_lockdir/acquired_epoch"
check "detached lock with dead pid is NOT stale inside TTL" "1" \
  "$(
    _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (4) …but a detached lock past its TTL still IS recoverable.
printf '%s\n' "$(($(date -u +%s) - 99999))" >"$stale_lockdir/acquired_epoch"
check "detached lock past TTL IS stale" "0" \
  "$(
    _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (5) A freshly-mkdir'd lock with NO metadata yet is the mkdir/write window — not stale.
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir"
check "half-written lock (no metadata) is NOT stale inside TTL" "1" \
  "$(
    _branch_op_lock_is_stale "$stale_lockdir" 600
    echo $?
  )"

# (6) …but an abandoned half-write is still recovered once it ages out (TTL 0 ⇒ any age qualifies).
check "half-written lock IS stale once past TTL" "0" \
  "$(
    _branch_op_lock_is_stale "$stale_lockdir" 0
    echo $?
  )"

# (7) `run` surfaces a failed release instead of reporting success over a leaked lock.
rm -rf "$stale_lockdir"
run_rc=0
# The wrapped command SUCCEEDS but leaves a stray file, so `rmdir` fails and release returns 3.
# Passing the absolute lockdir as $0 keeps this about the release path rather than about how the
# inner shell resolves a relative git-common-dir.
branch_op_lock_run "$stale_repo" -- bash -c ': >"$0/stray-file"' "$stale_lockdir" >/dev/null 2>&1 || run_rc=$?
check "run propagates a failed release (leaked lock)" "3" "$run_rc"
rm -rf "$stale_lockdir"

# ---------------------------------------------------------------------------
# `run` must PRESERVE a caller's pre-existing EXIT trap.
#
# This helper is sourceable and `worktree-claim.sh` releases its ownership mutex from an EXIT
# handler. A bare `trap - EXIT` after the wrapped command deleted that handler for the rest of the
# process, so a later exit left the CAS claim ref behind. Run it in a subshell so the assertion is
# about what the caller's own EXIT handler does at exit, not about this test's shell.
# ---------------------------------------------------------------------------
caller_trap_marker="$tmp/caller-exit-ran"
rm -f "$caller_trap_marker"
(
  # shellcheck source=branch-op-lock.sh
  source "$lock_tool"
  trap 'printf ran >"'"$caller_trap_marker"'"' EXIT
  branch_op_lock_run "$stale_repo" -- true >/dev/null 2>&1
) || true
check "run preserves the caller's pre-existing EXIT trap" "ran" \
  "$(cat "$caller_trap_marker" 2>/dev/null || echo MISSING)"

# …and with no caller trap installed, `run` must not ARM one.
#
# `trap -p EXIT` cannot express this assertion: on bash >= 5 it reports a handler inherited from an
# ancestor shell even when the current shell armed none, so an introspective check reads a dormant
# ancestor handler as "junk was restored" on GNU bash and as clean on bash 3.2. The observable
# consequence is what matters — an ancestor's handler must still be dormant when a shell that armed
# nothing of its own exits, so `run` must not resurrect it.
ancestor_marker="$tmp/ancestor-exit-ran"
early_verdict="$tmp/ancestor-early-verdict"
rm -f "$ancestor_marker" "$early_verdict"
(
  trap 'printf ran >"'"$ancestor_marker"'"' EXIT
  (
    # shellcheck source=branch-op-lock.sh
    source "$lock_tool"
    branch_op_lock_run "$stale_repo" -- true >/dev/null 2>&1
  )
  # The inner shell has exited. It armed no EXIT handler of its own, so this ancestor's handler must
  # not have fired yet — it belongs to *this* shell's exit, which has not happened.
  cat "$ancestor_marker" 2>/dev/null >"$early_verdict" || printf CLEAN >"$early_verdict"
) || true
check "run leaves EXIT clear when the caller had no trap" "CLEAN" \
  "$(cat "$early_verdict" 2>/dev/null || echo MISSING)"
rm -rf "$stale_lockdir"

# ---------------------------------------------------------------------------
# A lock whose metadata cannot be written must NOT be reported as acquired.
#
# An unchecked write failure left the holder with no `pid`/`host`, so staleness fell through to the
# age path and a waiter reaped the ACTIVE holder once the TTL elapsed. Simulate the failure by making
# the lock directory read-only after `mkdir` wins, which is what a full disk looks like to `printf`.
# ---------------------------------------------------------------------------
rm -rf "$stale_lockdir"
acquire_rc=0
metadata_err="$tmp/metadata-write.err"
# shellcheck disable=SC2329 # The sourced lock library calls these stand-ins.
(
  # shellcheck source=branch-op-lock.sh
  source "$lock_tool"
  # The token and start time are produced before `mkdir` and would otherwise consume the failing
  # `printf` calls below, making this case pass for an unrelated reason. Pin them to valid values.
  _branch_op_lock_new_token() { echo 0123456789abcdef; }
  _branch_op_lock_pid_start() { echo "fixture start time"; }
  # Fail every `printf` after the first, which is the one `branch_op_lock_dir` needs to report the
  # path. That lands the failure squarely on the metadata block — the same shape a full disk or
  # exhausted inodes produces — without depending on filesystem permissions.
  _pf_calls=0
  printf() {
    _pf_calls=$((_pf_calls + 1))
    ((_pf_calls >= 2)) && return 1
    # shellcheck disable=SC2059 # Passes on the format string its caller gave.
    builtin printf "$@"
  }
  branch_op_lock_acquire "$stale_repo" 5 600 >/dev/null 2>"$metadata_err"
) || acquire_rc=$?
check "acquire FAILS when its metadata cannot be written" "1" "$acquire_rc"
check "the failure is the metadata write, not an earlier refusal" "1" \
  "$(grep -q 'could not write its metadata' "$metadata_err" && echo 1 || echo 0)"
check "a metadata-write failure leaves NO lock dir behind" "0" \
  "$([[ -d "$stale_lockdir" ]] && echo 1 || echo 0)"

# ---------------------------------------------------------------------------
# Reclaiming a stale lock must act on the instance it JUDGED, not whatever occupies the path now.
#
# Without an identity check a waiter could decide "stale", have the directory replaced by a fresh
# holder in the meantime, and then delete that new holder's directory — two holders, one critical
# section. `_branch_op_lock_try_remove_stale` brackets its verdict with the directory's inode+token.
# ---------------------------------------------------------------------------
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir" # half-written ⇒ stale at TTL 0
ident_orig=$(_branch_op_lock_identity "$stale_lockdir")
check "identity is readable for an existing lock dir" "1" \
  "$([[ -n "$ident_orig" ]] && echo 1 || echo 0)"

# Replace the directory and confirm the identity actually changes — otherwise the guard below would
# pass vacuously. The replacement is a DIFFERENT HOLDER, so it writes its own token, and the token is
# what carries this assertion. A bare inode cannot: filesystems routinely hand the same inode number
# straight back after an rmdir (measured — overlayfs reuses it on every attempt, APFS never does), so
# an inode-only fixture asserts nothing on Linux while passing on macOS. That is exactly the case the
# identity function's token half exists for.
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir"
printf '%s\n' "replacement-holder-token" >"$stale_lockdir/token"
ident_new=$(_branch_op_lock_identity "$stale_lockdir")
check "a replaced lock dir has a DIFFERENT identity" "1" \
  "$([[ "$ident_orig" != "$ident_new" ]] && echo 1 || echo 0)"

# Positive control: an unreplaced stale dir IS reclaimed.
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir"
check "unreplaced stale lock IS reclaimed" "0" \
  "$(
    _branch_op_lock_try_remove_stale "$stale_lockdir" 0
    echo $?
  )"
check "reclaimed lock dir is gone" "0" \
  "$([[ -d "$stale_lockdir" ]] && echo 1 || echo 0)"

# NEGATIVE control — the race itself, made deterministic. Shadow the staleness test so it replaces
# the directory as a side effect, exactly as a competing waiter would between the verdict and the
# clear. The reclaim must decline, and the new holder's directory must survive untouched.
rm -rf "$stale_lockdir"
mkdir -p "$stale_lockdir"
race_out=$(
  # shellcheck source=branch-op-lock.sh
  source "$lock_tool"
  _branch_op_lock_is_stale() {
    rm -rf "$1"
    mkdir -p "$1" # a rival reclaimed and re-acquired under us
    printf 'newholder\n' >"$1/token"
    return 0 # …and we still say "stale", as the old code would
  }
  _branch_op_lock_try_remove_stale "$stale_lockdir" 0 || echo DECLINED
) || true
check "reclaim DECLINES when the dir was replaced mid-verdict" "DECLINED" "$race_out"
check "the replacement holder's dir SURVIVES the declined reclaim" "1" \
  "$([[ -d "$stale_lockdir" ]] && echo 1 || echo 0)"
check "the replacement holder's token is intact" "newholder" \
  "$(cat "$stale_lockdir/token" 2>/dev/null || echo MISSING)"
rm -rf "$stale_lockdir"

# ---------------------------------------------------------------------------
# Token generation must fail closed without real entropy (monorepo#2867).
#
# With `openssl` unusable and the `/dev/urandom` read failing, the fallback produced an EMPTY token and
# acquisition carried on, so ownership rested on the PID alone — and a detached lock's PID is dead by
# design, so release refused and the lock leaked until its TTL. Stub both sources and require the
# acquisition to refuse without leaving a lock directory behind.
# ---------------------------------------------------------------------------
rm -rf "$stale_lockdir"
entropy_rc=0
# shellcheck disable=SC2329 # The sourced lock library calls these stand-ins.
(
  # shellcheck source=branch-op-lock.sh
  source "$lock_tool"
  openssl() { return 1; }
  head() { return 1; }
  od() { return 1; }
  branch_op_lock_acquire "$stale_repo" 5 600 >/dev/null 2>&1
) || entropy_rc=$?
check "acquire FAILS when no entropy source yields a token" "1" "$entropy_rc"
check "an entropy failure leaves NO lock dir behind" "0" \
  "$([[ -d "$stale_lockdir" ]] && echo 1 || echo 0)"

# A source that answers with something other than hex is rejected too, not written as a token.
malformed_rc=0
# shellcheck disable=SC2329 # The sourced lock library calls these stand-ins.
(
  # shellcheck source=branch-op-lock.sh
  source "$lock_tool"
  openssl() { builtin printf 'not-a-token\n'; }
  head() { return 1; }
  od() { return 1; }
  branch_op_lock_acquire "$stale_repo" 5 600 >/dev/null 2>&1
) || malformed_rc=$?
check "acquire FAILS when the entropy source returns a malformed token" "1" "$malformed_rc"
check "a malformed token leaves NO lock dir behind" "0" \
  "$([[ -d "$stale_lockdir" ]] && echo 1 || echo 0)"

# Positive control: a source that answers with a valid token is accepted and that exact token is
# issued. Both sources are stubbed so the check does not depend on the host's entropy; the round-trip
# at the top of this file already exercises the real sources.
# shellcheck disable=SC2329 # The sourced lock library calls these stand-ins.
positive_token=$(
  # shellcheck source=branch-op-lock.sh
  source "$lock_tool"
  openssl() { builtin printf '0123456789abcdef\n'; }
  od() { return 1; }
  branch_op_lock_acquire "$stale_repo" 5 600 2>/dev/null
) || true
check "a source answering with a valid token has that token issued" "0123456789abcdef" "$positive_token"
check "the positive control holds the lock under that token" "0123456789abcdef" \
  "$(tr -d '[:space:]' <"$stale_lockdir/token" 2>/dev/null || echo MISSING)"
rm -rf "$stale_lockdir"

# ---------------------------------------------------------------------------
# Directory mtime must resolve on this host — the `echo 0` fallback made a NEW lock look ancient.
# ---------------------------------------------------------------------------
mtime_probe_dir="$tmp/mtime-probe"
mkdir -p "$mtime_probe_dir"
probe_mtime=$(_branch_op_lock_dir_mtime "$mtime_probe_dir" || echo FAILED)
check "dir mtime probe resolves on this host" "1" \
  "$([[ "$probe_mtime" =~ ^[0-9]+$ ]] && echo 1 || echo 0)"
# A just-created directory must read as ~0s old, never as 1970 (which is >= any TTL ⇒ instant reap).
# When every probe failed, probe_mtime holds the string FAILED, which arithmetic would treat as a
# variable name — aborting under `set -u` BEFORE the failure summary runs, so the operator sees a
# bash error instead of the failing check. Substitute an obviously-out-of-range age instead, and
# let the check below report it.
if [[ "$probe_mtime" =~ ^[0-9]+$ ]]; then
  probe_age=$(($(date -u +%s) - probe_mtime))
else
  probe_age=999999
fi
check "a brand-new dir is NOT already past a 600s TTL" "1" \
  "$([[ "$probe_age" -lt 600 ]] && echo 1 || echo 0)"
rm -rf "$mtime_probe_dir"
# ---------------------------------------------------------------------------
# A wrapped shell function that aborts under `set -u` never returns, so `run` must fail and must
# still release the lock (monorepo#3414). Bash 3.2 hands the safety-net trap status 0 for that
# abort, which read as the wrapped command succeeding. Each case runs in its own process, because
# the abort ends the shell it happens in.
abort_repo="$tmp/abort-repo"
git init -q -b main "$abort_repo"
abort_lockdir=$(branch_op_lock_dir "$abort_repo")
run_wrapped() { # <function body> — prints the status `run` reported for a function with that body
  local rc=0
  # shellcheck disable=SC2016 # The script text is expanded by the child shell, not here.
  env -u BRANCH_OP_LOCK_TEST_UNSET_VAR bash -c '
    set -euo pipefail
    # shellcheck source=branch-op-lock.sh
    source "$1"
    eval "wrapped() { $3; }"
    branch_op_lock_run "$2" -- wrapped
  ' _ "$lock_tool" "$abort_repo" "$1" >/dev/null 2>&1 || rc=$?
  echo "$rc"
}
# shellcheck disable=SC2016 # The body is expanded by the child shell, not here.
check "an aborted wrapped function makes run fail" "1" \
  "$([[ "$(run_wrapped ': "${BRANCH_OP_LOCK_TEST_UNSET_VAR}"')" -ne 0 ]] && echo 1 || echo 0)"
check "the lock is released after the aborted run" "0" "$([[ -d "$abort_lockdir" ]] && echo 1 || echo 0)"
# Controls: the handler must not turn a returning function into a failure, or swallow its status.
check "a wrapped function that returns still succeeds" "0" "$(run_wrapped ':')"
check "a wrapped function's own failure status is kept" "7" "$(run_wrapped 'return 7')"
check "the lock is released after the controls" "0" "$([[ -d "$abort_lockdir" ]] && echo 1 || echo 0)"
# ---------------------------------------------------------------------------
test_run_finished=1
if [[ "$failures" -gt 0 ]]; then
  printf '\n%d failure(s)\n' "$failures" >&2
  exit 1
fi
printf '\nall checks passed\n'
exit 0
