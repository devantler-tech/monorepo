#!/usr/bin/env bash
# test-inputs: .codex/hooks.json .claude/scripts/codex-worktree-retention.sh
# Tests for codex-lane-cleanup-hook.sh and the Codex Stop hook that runs it (monorepo#2831).
#
# The hook runs at the end of every Codex turn, so its contract with Codex is the point: it must
# return at once, print nothing on stdout, and exit 0 whatever happens (a Stop hook's exit 2 would
# make Codex continue the turn). It starts the clean-up at most once per interval and never twice
# at a time. Every case runs a stub retention script in a fixture Codex home; none touches the
# real ~/.codex of the machine running the suite.
set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
impl="${script_dir}/codex-lane-cleanup-hook.sh"
repo_root=$(cd "${script_dir}/../.." && pwd)
hooks_json="${repo_root}/.codex/hooks.json"

failures=0
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  failures=$((failures + 1))
}
ok() { printf 'ok: %s\n' "$*"; }

tmp=$(mktemp -d) || {
  echo 'cannot create a temp dir' >&2
  exit 2
}
tests_finished=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
cleanup() {
  local status=$?
  rm -rf -- "$tmp"
  if [ "$tests_finished" != 1 ]; then
    echo "FAIL: the suite aborted before finishing (status ${status})" >&2
    exit 1
  fi
}
trap cleanup EXIT
tmp=$(cd -P -- "$tmp" && pwd -P) || exit 2

home="${tmp}/codex"
state="${home}/lane-cleanup"
calls="${tmp}/calls"
# Stub retention: records its arguments and the archive folder and Codex home it got, then waits
# while $tmp/hold exists.
stub="${tmp}/retention.sh"
cat >"$stub" <<EOF
#!/bin/bash
printf '%s archive=%s home=%s\n' "\$*" "\${CODEX_WORKTREE_RETENTION_ARCHIVE_DIR:-}" "\${CODEX_WORKTREE_RETENTION_HOME:-}" >>'${calls}'
while [ -e '${tmp}/hold' ]; do sleep 0.1; done
echo 'codex-worktree-retention: summary: stub'
EOF
chmod +x "$stub"

# hook [env...] runs the hook with a hook-shaped JSON on stdin; sets out, err, rc.
hook() {
  printf '{"session_id":"thr_1","hook_event_name":"Stop","cwd":"/","stop_hook_active":false}' |
    env CODEX_LANE_CLEANUP_HOME="$home" CODEX_LANE_CLEANUP_RETENTION="$stub" "$@" \
      bash "$impl" >"${tmp}/out" 2>"${tmp}/err"
  rc=$?
  out=$(cat "${tmp}/out")
  err=$(cat "${tmp}/err")
}
ncalls() { if [ -f "$calls" ]; then grep -c . "$calls"; else echo 0; fi; }
# wait_for <test command...> waits up to 10 s for a condition.
wait_for() {
  local i=0
  while [ "$i" -lt 100 ]; do
    "$@" && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}
lock_gone() { [ ! -e "${state}/running" ]; }
called() { [ "$(ncalls)" -ge "$1" ]; }

# 1. The first turn end starts the clean-up, detached, with apply and the 24-hour window, and the
#    hook itself returns at once with nothing on stdout or stderr and exit 0.
: >"${tmp}/hold"
start=$(date +%s)
hook
[ "$rc" -eq 0 ] || fail "1: the hook exited ${rc}"
[ -z "$out" ] || fail "1: the hook printed on stdout: $out"
[ -z "$err" ] || fail "1: the hook printed on stderr: $err"
[ $(($(date +%s) - start)) -lt 5 ] || fail '1: the hook waited for the clean-up'
wait_for called 1 || fail '1: the clean-up was not started'
[ "$(head -1 "$calls" 2>/dev/null)" = "apply 24h archive= home=${home}" ] || fail "1: the clean-up got other arguments: $(cat "$calls")"
[ -d "${state}/running" ] || fail '1: no lock while the clean-up runs'
[ "$failures" -eq 0 ] && ok '1: a turn end starts one detached clean-up and returns at once'

# 2. While it runs, another turn end (once the interval has passed) starts no second one.
rm -f "${state}/last-start"
hook
[ "$rc" -eq 0 ] && [ -z "$out" ] || fail "2: the hook exited ${rc} or printed: $out"
sleep 0.5
[ "$(ncalls)" -eq 1 ] || fail "2: a second clean-up started while the first still ran"
rm -f "${tmp}/hold"
wait_for lock_gone || fail '2: the lock was not released when the clean-up finished'
grep -qF 'summary: stub' "${state}/worktree-retention.log" || fail '2: the clean-up output is not in the log'
[ "$failures" -eq 0 ] && ok '2: never two clean-ups at a time; the lock goes with the clean-up'

# 3. A start records the time; within the interval after it, a turn end starts nothing.
hook
wait_for called 2 || fail "3: no clean-up started with no earlier start recorded"
wait_for lock_gone || fail "3: the lock was not released"
hook
[ "$rc" -eq 0 ] && [ -z "$out" ] || fail "3: the hook exited ${rc} or printed: $out"
sleep 0.5
[ "$(ncalls)" -eq 2 ] || fail "3: a clean-up started within the interval"

# 4. After the interval it starts again.
touch -t "$(date -v-2H +%Y%m%d%H%M 2>/dev/null || date -d "2 hours ago" +%Y%m%d%H%M)" "${state}/last-start"
hook
wait_for called 3 || fail "4: no clean-up started after the interval"
wait_for lock_gone || fail '4: the lock was not released'

# 5. A lock left by a clean-up that died is taken over; one held by a live process is not.
rm -f "${state}/last-start"
mkdir -p "${state}/running" && printf '999999\n' >"${state}/running/pid"
hook
wait_for called 4 || fail '5: a dead clean-up'"'"'s lock blocked a new one'
wait_for lock_gone || fail '5: the lock was not released'
rm -f "${state}/last-start"
mkdir -p "${state}/running" && printf '%s\n' "$$" >"${state}/running/pid"
hook
sleep 0.5
[ "$(ncalls)" -eq 4 ] || fail '5: a live clean-up'"'"'s lock was taken over'
# The same live pid in a lock older than 6 hours: a pid that outlived a restart in another
# process must not stop every clean-up after it.
touch -t "$(date -v-7H +%Y%m%d%H%M 2>/dev/null || date -d "7 hours ago" +%Y%m%d%H%M)" "${state}/running"
hook
wait_for called 5 || fail '5: a lock older than 6 hours whose pid is alive blocked a new clean-up'
wait_for lock_gone || fail '5: the lock taken over after 6 hours was not released'
rm -rf "${state}/running"

# 6. A clean-up that cannot start still leaves the turn alone, and says why in the log.
rm -f "${state}/last-start"
hook CODEX_LANE_CLEANUP_RETENTION="${tmp}/missing.sh"
[ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ] || fail "6: a missing retention script changed the hook's result: rc=${rc} out=${out} err=${err}"
grep -qF 'cannot start: the retention script' "${state}/worktree-retention.log" || fail '6: the log does not say why'
lock_gone || fail '6: the lock was left behind'

# 7. A Codex home it cannot write to is still exit 0 with nothing printed.
blocked="${tmp}/blocked"
: >"$blocked" # a file where the home's folder would be
printf '{}' | env CODEX_LANE_CLEANUP_HOME="${blocked}/codex" CODEX_LANE_CLEANUP_RETENTION="$stub" \
  bash "$impl" >"${tmp}/out" 2>"${tmp}/err"
rc=$?
[ "$rc" -eq 0 ] && [ ! -s "${tmp}/out" ] && [ ! -s "${tmp}/err" ] || fail "7: an unwritable home changed the hook's result: rc=${rc}"

# 8. The real retention script is the default, and refuses nothing the hook passes it: 24h is a
#    valid window, and the hook names it.
grep -qF 'codex-worktree-retention.sh' "$impl" || fail '8: the hook does not default to codex-worktree-retention.sh'
CODEX_WORKTREE_RETENTION_HOME="${tmp}/no-home" bash "${script_dir}/codex-worktree-retention.sh" dry-run 24h >/dev/null 2>&1 ||
  fail '8: the retention script refused the 24h window the hook passes'

# 9. The repository's Codex hook file runs this script on Stop, from the main checkout, without
#    a matcher (Codex ignores one for Stop) and with a short timeout.
if ! command -v jq >/dev/null 2>&1; then
  fail '9: jq is needed to read .codex/hooks.json'
elif ! jq -e . "$hooks_json" >/dev/null 2>&1; then
  fail "9: ${hooks_json} is missing or not JSON"
else
  cmd=$(jq -r '[.hooks.Stop[]?.hooks[]? | select(.type == "command") | .command] | .[]' "$hooks_json")
  [ "$(printf '%s\n' "$cmd" | grep -c 'codex-lane-cleanup-hook\.sh')" -eq 1 ] ||
    fail "9: the Stop hooks do not run codex-lane-cleanup-hook.sh exactly once: $cmd"
  grep -qF 'git rev-parse --path-format=absolute --git-common-dir' <<<"$cmd" ||
    fail "9: the Stop hook does not resolve the main checkout: $cmd"
  t=$(jq '[.hooks.Stop[]?.hooks[]? | select(.command | test("codex-lane-cleanup-hook")) | .timeout] | .[0]' "$hooks_json")
  case "$t" in '' | null | *[!0-9]*) fail "9: the Stop hook has no timeout: $t" ;; *) [ "$t" -le 60 ] || fail "9: the Stop hook timeout ${t}s is long" ;; esac
  jq -e '.hooks.Stop | length == 1 and (.[0] | (has("matcher") | not) and (.hooks | length == 1))' \
    "$hooks_json" >/dev/null || fail '9: Stop must have one hook group and no matcher'
  # Expand the command as Codex's shell would, from inside this checkout, with the interpreter
  # swapped for printf: it must name the hook in the repository's main checkout. (From a linked
  # worktree that copy may predate this change, so it is named here, not run.)
  case "$cmd" in
  '/bin/bash '*) ;;
  *) fail "9: the Stop hook does not start with /bin/bash: $cmd" ;;
  esac
  got=$(cd "$repo_root" && /bin/bash -c "printf %s ${cmd#/bin/bash }" 2>/dev/null)
  main_checkout=$(dirname "$(git -C "$repo_root" rev-parse --path-format=absolute --git-common-dir)")
  [ "$got" = "${main_checkout}/.claude/scripts/codex-lane-cleanup-hook.sh" ] ||
    fail "9: the Stop hook resolves to ${got}, not the main checkout's hook"
fi

# 10. The archive folder named in <codex home>/lane-cleanup/archive-dir is handed to the clean-up;
#     without that file it gets none (case 1).
rm -f "${state}/last-start"
printf '%s\n' "${tmp}/archive volume" >"${state}/archive-dir"
hook
wait_for called 6 || fail '10: no clean-up started with an archive folder configured'
[ "$(tail -n 1 "$calls" 2>/dev/null)" = "apply 24h archive=${tmp}/archive volume home=${home}" ] ||
  fail "10: the clean-up did not get the archive folder: $(cat "$calls")"
grep -qF "archive ${tmp}/archive volume" "${state}/worktree-retention.log" || fail '10: the log does not name the archive folder'
rm -f "${state}/archive-dir"
wait_for lock_gone || fail '10: the lock was not released'

# 11. A dead clean-up's lock is replaced by one turn at a time: while another turn holds the
#     takeover guard, a turn end leaves the lock alone and starts nothing. A guard left by a turn
#     that died is cleared, and the turn after that takes over.
rm -f "${state}/last-start"
mkdir -p "${state}/running" "${state}/running.takeover" && printf '999999\n' >"${state}/running/pid"
hook
sleep 0.5
[ "$(ncalls)" -eq 6 ] || fail '11: a clean-up started while another turn held the takeover guard'
[ "$(cat "${state}/running/pid" 2>/dev/null)" = 999999 ] || fail '11: the lock was replaced while another turn held the takeover guard'
touch -t "$(date -v-2M +%Y%m%d%H%M 2>/dev/null || date -d "2 minutes ago" +%Y%m%d%H%M)" "${state}/running.takeover"
hook
sleep 0.5
[ ! -e "${state}/running.takeover" ] || fail '11: a takeover guard left by a dead turn was not cleared'
[ "$(ncalls)" -eq 6 ] || fail '11: the turn that cleared a dead guard also took over'
hook
wait_for called 7 || fail '11: no turn took over once the dead guard was cleared'
wait_for lock_gone || fail '11: the lock was not released'
[ ! -e "${state}/running.takeover" ] || fail '11: the takeover guard was left behind'

# 12. The clean-up writes its own pid into the lock, and at the end releases the lock only while it
#     still holds it.
rm -f "${state}/last-start"
: >"${tmp}/hold"
hook
wait_for called 8 || fail '12: no clean-up started'
job=$(cat "${state}/running/pid" 2>/dev/null)
case "$job" in '' | *[!0-9]*) fail "12: the clean-up did not write its pid into the lock: ${job}" ;; *)
  kill -0 "$job" 2>/dev/null || fail "12: the pid in the lock, ${job}, is not running"
  ;;
esac
printf '%s\n' "$$" >"${state}/running/pid" # as if another turn had taken the lock meanwhile
rm -f "${tmp}/hold"
job_done() { [ -n "$job" ] && ! kill -0 "$job" 2>/dev/null; }
wait_for job_done || fail '12: the clean-up did not finish'
[ -d "${state}/running" ] || fail '12: the clean-up removed a lock it no longer held'
rm -rf "${state}/running"
[ "$failures" -eq 0 ] && ok '10-12: archive folder and home passed; one takeover at a time; a lock is released only by its holder'

wait_for lock_gone || :
tests_finished=1
if [ "$failures" -gt 0 ]; then
  printf '%d failure(s)\n' "$failures" >&2
  exit 1
fi
echo 'all codex-lane-cleanup-hook tests passed'
