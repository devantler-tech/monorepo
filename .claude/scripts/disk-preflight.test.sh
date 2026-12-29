#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/guides/cadence.md .claude/scripts/board-archive.sh
# test-inputs: .claude/scripts/board-archive.test.sh
# test-inputs: .claude/scripts/graphql-availability.sh .claude/scripts/graphql-availability.test.sh
# test-inputs: .claude/scripts/review-lane-health.sh .claude/scripts/review-lane-health.test.sh
# test-inputs: .github/workflows/ci.yaml AGENTS.md
# Contract tests for disk-preflight.sh.
#
# A fake `df` first on PATH replays a chosen report, so every verdict is provable on any host
# and no assertion depends on how full the machine running the tests happens to be. The
# property that matters most is the fail-closed one: every way the measurement can fail must
# exit 2, never 0 — a run treats only a clean 0 as room for heavy work.
set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
impl="${script_dir}/disk-preflight.sh"

pass=0
failures=0
ok() {
  pass=$((pass + 1))
  printf '  ok   %s\n' "$1"
}
bad() {
  failures=$((failures + 1))
  printf '  FAIL %s\n     %s\n' "$1" "${2:-}"
}

fixture=$(mktemp -d) || {
  printf 'cannot create a fixture directory\n' >&2
  exit 2
}
test_run_completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf -- "$fixture"
  if [ "${test_run_completed}" != 1 ]; then
    echo "disk-preflight.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
mkdir -p "$fixture/bin" "$fixture/vol"

GB=1048576 # KB per GB
lane=''    # LANE_MEMORY_DIR for run(); only a kagent run has one

# fake_df <available-kb> — a POSIX df report whose data line has a space in the filesystem
# name, so a parser reading columns by position would take the wrong one.
fake_df() {
  cat >"$fixture/bin/df" <<EOF
#!/usr/bin/env bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'map auto home   500000000 100000000 %s    17%%    /Volumes/Data\n' "$1"
EOF
  chmod +x "$fixture/bin/df"
}

# fake_df_raw <script body> — a df that does something else entirely.
fake_df_raw() {
  printf '#!/usr/bin/env bash\n%s\n' "$1" >"$fixture/bin/df"
  chmod +x "$fixture/bin/df"
}

run() { # [args...] -> sets out, rc
  out=$(LANE_MEMORY_DIR="$lane" PATH="$fixture/bin:$PATH" bash "$impl" "$@" 2>&1)
  rc=$?
}

printf 'disk-preflight.sh contract tests\n'

# --- verdicts ---------------------------------------------------------------------
fake_df $((25 * GB))
run 20 "$fixture/vol"
if [ "$rc" -eq 0 ] && grep -q 'OK — 25 GB free on the volume holding' <<<"$out" &&
  grep -q '(threshold 20 GB)' <<<"$out"; then
  ok "enough free space exits 0 and prints the free GB and the threshold"
else
  bad "enough free space exits 0 and prints the free GB and the threshold" "rc=$rc $out"
fi

fake_df $((20 * GB))
run 20 "$fixture/vol"
if [ "$rc" -eq 0 ]; then
  ok "exactly the threshold is enough"
else bad "exactly the threshold is enough" "rc=$rc $out"; fi

fake_df $((20 * GB - 1))
run 20 "$fixture/vol"
if [ "$rc" -eq 1 ] && grep -q 'LOW — 19 GB free' <<<"$out"; then
  ok "one KB under the threshold exits 1"
else
  bad "one KB under the threshold exits 1" "rc=$rc $out"
fi

# --- the threshold ----------------------------------------------------------------
fake_df $((15 * GB))
run "" "$fixture/vol"
if [ "$rc" -eq 1 ] && grep -q '(threshold 20 GB)' <<<"$out"; then
  ok "the threshold defaults to 20 GB"
else
  bad "the threshold defaults to 20 GB" "rc=$rc $out"
fi

out=$(PATH="$fixture/bin:$PATH" DISK_PREFLIGHT_MIN_FREE_GB=10 bash "$impl" "" "$fixture/vol" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q '(threshold 10 GB)' <<<"$out"; then
  ok "DISK_PREFLIGHT_MIN_FREE_GB overrides the default"
else
  bad "DISK_PREFLIGHT_MIN_FREE_GB overrides the default" "rc=$rc $out"
fi

out=$(PATH="$fixture/bin:$PATH" DISK_PREFLIGHT_MIN_FREE_GB=10 bash "$impl" 16 "$fixture/vol" 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && grep -q '(threshold 16 GB)' <<<"$out"; then
  ok "an argument overrides the environment"
else
  bad "an argument overrides the environment" "rc=$rc $out"
fi

run 08 "$fixture/vol"
if [ "$rc" -eq 0 ] && grep -q '(threshold 8 GB)' <<<"$out"; then
  ok "a leading zero is read as decimal, not octal"
else
  bad "a leading zero is read as decimal, not octal" "rc=$rc $out"
fi

for arg in abc -5 1.5 12345678; do
  run "$arg" "$fixture/vol"
  if [ "$rc" -eq 2 ] && grep -q 'UNKNOWN' <<<"$out"; then
    ok "a malformed threshold ($arg) exits 2"
  else
    bad "a malformed threshold ($arg) exits 2" "rc=$rc $out"
  fi
done

# --- fail closed: every failed or unreadable measurement is 2 ----------------------
fake_df_raw 'echo "df: cannot stat" >&2; exit 1'
run 20 "$fixture/vol"
if [ "$rc" -eq 2 ] && grep -q 'df failed' <<<"$out"; then
  ok "a failing df exits 2"
else bad "a failing df exits 2" "rc=$rc $out"; fi

fake_df_raw 'exit 0'
run 20 "$fixture/vol"
if [ "$rc" -eq 2 ]; then
  ok "an empty df report exits 2"
else bad "an empty df report exits 2" "rc=$rc $out"; fi

fake_df_raw 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x - - - - /\n"'
run 20 "$fixture/vol"
if [ "$rc" -eq 2 ] && grep -q 'cannot parse' <<<"$out"; then
  ok "an unparseable df report exits 2"
else bad "an unparseable df report exits 2" "rc=$rc $out"; fi

fake_df_raw 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/a 9 1 99999999999 1%% /\n/dev/b 9 1 99999999999 1%% /x\n"'
run 20 "$fixture/vol"
if [ "$rc" -eq 2 ]; then
  ok "a report with more than one data line exits 2"
else bad "a report with more than one data line exits 2" "rc=$rc $out"; fi

fake_df_raw 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/a 9 1 99999999999999999999 1%% /\n"'
run 20 "$fixture/vol"
if [ "$rc" -eq 2 ]; then
  ok "an implausibly large free figure exits 2 instead of wrapping"
else bad "an implausibly large free figure exits 2 instead of wrapping" "rc=$rc $out"; fi

# #3681 review: a name that itself looks like the columns must not be read as the columns.
fake_df_raw 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\nmap 1 2 999999999 1%% /name 500000000 499000000 1024 99%% /\n"'
run 20 "$fixture/vol"
if [ "$rc" -eq 2 ] && grep -q "ambiguous" <<<"$out"; then
  ok "a data line with two column runs exits 2"
else bad "a data line with two column runs exits 2" "rc=$rc $out"; fi

# #3681 review: an abort after the measurement (here the verdict cannot be written) is
# UNKNOWN, never the 1 that errexit would otherwise report as a LOW verdict.
fake_df $((25 * GB))
out=$(PATH="$fixture/bin:$PATH" bash "$impl" 20 "$fixture/vol" 2>&1 >&-)
rc=$?
if [ "$rc" -eq 2 ] && grep -q "aborted before finishing" <<<"$out"; then
  ok "a verdict that cannot be written exits 2"
else bad "a verdict that cannot be written exits 2" "rc=$rc $out"; fi

fake_df $((25 * GB))
run 20 "$fixture/does-not-exist"
if [ "$rc" -eq 2 ] && grep -q 'not a directory' <<<"$out"; then
  ok "a missing path exits 2"
else bad "a missing path exits 2" "rc=$rc $out"; fi

run 20 "$fixture/vol" extra
if [ "$rc" -eq 2 ]; then
  ok "an extra argument exits 2"
else bad "an extra argument exits 2" "rc=$rc $out"; fi

# --- the kagent sandbox: 8 GB per run on /data, where df knows no free space (#5394) ---
sandbox_df() { # <used-kb> [mounted-on]
  fake_df_raw "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\nnone 9007199254740988 $1 9007199253133916 1%% ${2:-/data}\\n'"
}
lane=/lane/memory

sandbox_df $((3 * GB))
run "" "$fixture/vol"
if [ "$rc" -eq 0 ] && grep -q 'OK — 5 GB free of the 8 GB' <<<"$out" && grep -q '(threshold 2 GB)' <<<"$out"; then
  ok "a kagent run is measured against its 8 GB"
else bad "a kagent run is measured against its 8 GB" "rc=$rc $out"; fi

sandbox_df $((6 * GB + 1))
run "" "$fixture/vol"
if [ "$rc" -eq 1 ] && grep -q 'LOW — 1 GB free' <<<"$out"; then
  ok "less than 2 of the 8 GB left exits 1"
else bad "less than 2 of the 8 GB left exits 1" "rc=$rc $out"; fi

sandbox_df $((11 * GB))
run "" "$fixture/vol"
if [ "$rc" -eq 1 ] && grep -q 'LOW — 0 GB free' <<<"$out"; then
  ok "a run over its 8 GB exits 1"
else bad "a run over its 8 GB exits 1" "rc=$rc $out"; fi

sandbox_df $((3 * GB))
run 20 "$fixture/vol"
if [ "$rc" -eq 1 ] && grep -q '(threshold 20 GB)' <<<"$out"; then
  ok "a threshold that is asked for also holds in a kagent run"
else bad "a threshold that is asked for also holds in a kagent run" "rc=$rc $out"; fi

for used in 99999999999999999999 -; do
  sandbox_df "$used"
  run "" "$fixture/vol"
  if [ "$rc" -eq 2 ]; then
    ok "an unreadable used figure ($used) exits 2"
  else bad "an unreadable used figure ($used) exits 2" "rc=$rc $out"; fi
done

for mount in / /database /data/other; do
  sandbox_df $((3 * GB)) "$mount"
  run "" "$fixture/vol"
  if [ "$rc" -eq 2 ]; then
    ok "the 8 GB say nothing about $mount"
  else bad "the 8 GB say nothing about $mount" "rc=$rc $out"; fi
done

lane=''
sandbox_df $((3 * GB))
run "" "$fixture/vol"
if [ "$rc" -eq 2 ]; then
  ok "outside a kagent run, /data gets no 8 GB"
else bad "outside a kagent run, /data gets no 8 GB" "rc=$rc $out"; fi

# --- the real df: the default path is this checkout's volume -----------------------
out=$(bash "$impl" 0 2>&1)
rc=$?
repo_root=$(cd "$script_dir/../.." && pwd -P)
if [ "$rc" -eq 0 ] && grep -qF "$repo_root (threshold 0 GB)" <<<"$out"; then
  ok "with the real df, the default path is the checkout and a 0 GB threshold passes"
else
  bad "with the real df, the default path is the checkout and a 0 GB threshold passes" "rc=$rc $out"
fi

printf '\n%d passed, %d failed\n' "$pass" "$failures"
test_run_completed=1
[ "$failures" -eq 0 ]
