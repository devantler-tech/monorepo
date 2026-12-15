#!/usr/bin/env bash
# test-inputs: .claude/scripts/test-fixture-lib.shlib
# test-inputs: .claude/scripts/codex-evidence-retention.sh .claude/scripts/codex-evidence-retention.test.sh
# test-inputs: .claude/scripts/build-cache-reclaim.sh .claude/scripts/build-cache-reclaim.test.sh
# test-inputs: .claude/scripts/cleanup-trap-census-go/go.mod
# test-inputs: .claude/scripts/codex-worktree-retention.sh
# test-inputs: .claude/scripts/codex-worktree-retention.test.sh .github/workflows/ci.yaml
# Contract tests for codex-transcript-retention.sh (monorepo#4136).
#
# Every case runs against a fixture Codex home and a fake open-file lister, so no assertion
# depends on, or touches, the real ~/.codex of the machine running the tests. The properties
# that matter most are the fail-closed ones: a file still open, a file not shaped like a
# transcript, a symbolic link, a young file and an unreadable open-file list must all survive.
set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
impl="${script_dir}/codex-transcript-retention.sh"
# shellcheck source=.claude/scripts/test-fixture-lib.shlib
source "$script_dir/test-fixture-lib.shlib" || exit 2

pass=0
failures=0

fixture=$(mktemp -d) || {
  printf 'cannot create a fixture directory\n' >&2
  exit 2
}
test_run_completed=0
trap 'test_fixture_exit "$?" "$fixture" "$test_run_completed" codex-transcript-retention.test.sh' EXIT
# Physical path: on macOS mktemp answers under /var, which is /private/var, and a real lsof
# names open files by the physical path.
fixture=$(cd -P -- "$fixture" && pwd -P) || exit 2

home="$fixture/codex"
bin="$fixture/bin"
mkdir -p "$home/sessions/2026/09/01" "$home/archived_sessions" "$bin"

# age <path> <days> sets a file's modification time that many days back.
age() {
  local stamp
  stamp=$(date -v-"$2"d +%Y%m%d%H%M 2>/dev/null || date -d "$2 days ago" +%Y%m%d%H%M)
  touch -h -t "$stamp" "$1"
}

# fake_lsof <path>... writes an lsof that reports exactly these paths as open.
fake_lsof() {
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "p1\\n"\n'
    printf 'printf "n/dev/null\\n"\n'
    for p in "$@"; do printf 'printf "n%%s\\n" %q\n' "$p"; done
  } >"$bin/lsof"
  chmod +x "$bin/lsof"
}

seed() {
  rm -rf -- "$home/sessions" "$home/archived_sessions"
  mkdir -p "$home/sessions/2026/09/01" "$home/archived_sessions"
  old_live="$home/sessions/2026/09/01/rollout-2026-09-01T00-00-00-old.jsonl"
  old_arch="$home/archived_sessions/rollout-2026-09-01T00-00-00-old.jsonl.zst"
  young_arch="$home/archived_sessions/rollout-2026-10-14T00-00-00-young.jsonl.zst"
  open_arch="$home/archived_sessions/rollout-2026-09-02T00-00-00-open.jsonl.zst"
  other="$home/archived_sessions/notes-old.txt"
  spaced="$home/archived_sessions/rollout-2026-09-03 spaced.jsonl"
  for f in "$old_live" "$old_arch" "$young_arch" "$open_arch" "$other" "$spaced"; do
    printf 'x\n' >"$f"
  done
  link="$home/archived_sessions/rollout-2026-09-04T00-00-00-link.jsonl"
  ln -s "$old_arch" "$link"
  for f in "$old_live" "$old_arch" "$open_arch" "$other" "$spaced" "$link"; do age "$f" 30; done
  age "$young_arch" 2
}

run() { # [args...] -> sets out, rc
  out=$(CODEX_TRANSCRIPT_RETENTION_HOME="$home" CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" \
    bash "$impl" "$@" 2>&1)
  rc=$?
}

printf 'codex-transcript-retention.sh contract tests\n'

# --- dry-run removes nothing --------------------------------------------------------
seed
fake_lsof "$open_arch"
run dry-run 14
if [ "$rc" = 0 ] && [ -e "$old_live" ] && [ -e "$old_arch" ] && grep -q 'would remove=3' <<<"$out"; then
  record_fixture_pass 'dry-run counts the three old, closed transcripts and deletes nothing'
else
  record_fixture_failure 'dry-run' "rc=$rc out=$out"
fi

# --- apply removes exactly the old, closed transcripts ------------------------------
run apply 14
if [ "$rc" = 0 ] && [ ! -e "$old_live" ] && [ ! -e "$old_arch" ] && [ ! -e "$spaced" ]; then
  record_fixture_pass 'apply removes old closed transcripts in sessions/ and archived_sessions/, spaces included'
else
  record_fixture_failure 'apply removes old transcripts' "rc=$rc out=$out"
fi
if [ -e "$young_arch" ]; then record_fixture_pass 'a transcript younger than the age line is kept'; else record_fixture_failure 'young kept' "$out"; fi
if [ -e "$open_arch" ]; then record_fixture_pass 'a transcript a process holds open is kept'; else record_fixture_failure 'open kept' "$out"; fi
if grep -q 'kept_open=1' <<<"$out"; then record_fixture_pass 'the open transcript is reported as kept_open'; else record_fixture_failure 'kept_open count' "$out"; fi
if [ -e "$other" ]; then record_fixture_pass 'a file not named like a transcript is kept'; else record_fixture_failure 'non-transcript kept' "$out"; fi
if [ -L "$link" ]; then record_fixture_pass 'a symbolic link is never removed'; else record_fixture_failure 'symlink kept' "$out"; fi

# --- a home reached through a linked parent still recognises open files ------------
seed
fake_lsof "$open_arch"
ln -s "$fixture" "$fixture.alias"
out=$(CODEX_TRANSCRIPT_RETENTION_HOME="$fixture.alias/codex" CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" \
  bash "$impl" apply 14 2>&1)
rc=$?
rm -f "$fixture.alias"
if [ "$rc" = 0 ] && [ -e "$open_arch" ] && [ ! -e "$old_arch" ]; then
  record_fixture_pass 'through a linked parent path, an open transcript (named by its physical path) is kept'
else
  record_fixture_failure 'linked parent path keeps open file' "rc=$rc out=$out"
fi

# --- an unreadable open-file list removes nothing -----------------------------------
seed
printf '#!/usr/bin/env bash\nexit 3\n' >"$bin/lsof"
chmod +x "$bin/lsof"
run apply 14
if [ "$rc" = 2 ] && [ -e "$old_live" ] && [ -e "$old_arch" ] && grep -q 'UNKNOWN' <<<"$out"; then
  record_fixture_pass 'a failed open-file list exits 2 and removes nothing'
else
  record_fixture_failure 'failed lsof fails closed' "rc=$rc out=$out"
fi
printf '#!/usr/bin/env bash\nexit 0\n' >"$bin/lsof"
run apply 14
if [ "$rc" = 2 ] && [ -e "$old_arch" ]; then
  record_fixture_pass 'an empty open-file list exits 2 and removes nothing'
else
  record_fixture_failure 'empty lsof fails closed' "rc=$rc out=$out"
fi

# --- a root that is a symbolic link is refused --------------------------------------
seed
fake_lsof
mv "$home/archived_sessions" "$fixture/elsewhere"
ln -s "$fixture/elsewhere" "$home/archived_sessions"
run apply 14
if [ "$rc" = 2 ] && [ -e "$fixture/elsewhere/rollout-2026-09-01T00-00-00-old.jsonl.zst" ]; then
  record_fixture_pass 'a symlinked archived_sessions root is refused and nothing in it is removed'
else
  record_fixture_failure 'symlinked root refused' "rc=$rc out=$out"
fi
rm -f "$home/archived_sessions"
rm -rf "$fixture/elsewhere"

# --- a partial lsof enumeration (non-zero exit WITH output) removes nothing -----------
seed
{
  printf '#!/usr/bin/env bash\nprintf "p1\\nn/dev/null\\n"\nexit 1\n'
} >"$bin/lsof"
chmod +x "$bin/lsof"
run apply 14
if [ "$rc" = 2 ] && [ -e "$old_live" ] && [ -e "$old_arch" ]; then
  record_fixture_pass 'lsof exiting 1 with a non-empty list is treated as partial: exit 2, nothing removed'
else
  record_fixture_failure 'partial lsof fails closed' "rc=$rc out=$out"
fi

# --- a transcript opened after the first snapshot is kept ---------------------------
seed
calls="$fixture/lsof-calls"
: >"$calls"
cat >"$bin/lsof" <<LSOF
#!/usr/bin/env bash
printf 'x\n' >> '$calls'
printf 'p1\nn/dev/null\n'
if [ "\$(wc -l < '$calls')" -gt 1 ]; then printf 'n%s\n' '$old_arch'; fi
LSOF
chmod +x "$bin/lsof"
run apply 14
if [ "$rc" = 0 ] && [ -e "$old_arch" ] && [ ! -e "$old_live" ] &&
  grep -q 'kept_open=1 ' <<<"$out" && grep -q 'kept_written=0 ' <<<"$out"; then
  record_fixture_pass 'a transcript a session opens after the first open-file read is kept and reported as kept_open'
else
  record_fixture_failure 'late open kept' "rc=$rc out=$out"
fi

# --- a transcript written after the first scan is kept ------------------------------
# Call 1 is the first open-file read, 2 the sessions/ batch, 3 the archived_sessions/ batch:
# the write lands after archived_sessions/ was listed and before its batch is re-checked.
seed
: >"$calls"
cat >"$bin/lsof" <<LSOF
#!/usr/bin/env bash
printf 'x\n' >> '$calls'
printf 'p1\nn/dev/null\n'
if [ "\$(wc -l < '$calls')" -gt 2 ]; then touch '$old_arch'; fi
LSOF
chmod +x "$bin/lsof"
run apply 14
if [ "$rc" = 0 ] && [ -e "$old_arch" ] && grep -q 'kept_written=1' <<<"$out"; then
  record_fixture_pass 'a transcript written after the first scan is kept and reported as kept_written'
else
  record_fixture_failure 'late write kept' "rc=$rc out=$out"
fi

# --- a list that cannot be counted removes nothing ---------------------------------
seed
fake_lsof
printf '#!/bin/sh\ncat > /dev/null\nexit 1\n' >"$bin/wc"
chmod +x "$bin/wc"
out=$(PATH="$bin:$PATH" CODEX_TRANSCRIPT_RETENTION_HOME="$home" CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" \
  bash "$impl" apply 14 2>&1)
rc=$?
rm -f "$bin/wc"
if [ "$rc" = 2 ] && [ -e "$old_live" ] && [ -e "$old_arch" ] && grep -q 'could not be counted' <<<"$out"; then
  record_fixture_pass 'a failing line count exits 2 and removes nothing'
else
  record_fixture_failure 'uncountable list fails closed' "rc=$rc out=$out"
fi

# --- a failing list stage removes nothing -------------------------------------------
seed
fake_lsof
printf '#!/bin/sh\ncat > /dev/null\nexit 1\n' >"$bin/sort"
chmod +x "$bin/sort"
out=$(PATH="$bin:$PATH" CODEX_TRANSCRIPT_RETENTION_HOME="$home" CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" \
  bash "$impl" apply 14 2>&1)
rc=$?
rm -f "$bin/sort"
if [ "$rc" = 2 ] && [ -e "$old_live" ] && [ -e "$old_arch" ]; then
  record_fixture_pass 'a failing sort while building the lists exits 2 and removes nothing'
else
  record_fixture_failure 'failed list stage fails closed' "rc=$rc out=$out"
fi

# --- a path holding a line break keeps its whole root -------------------------------
seed
fake_lsof
nl_dir="$home/sessions/2026/09/a
b"
mkdir -p "$nl_dir"
printf 'x\n' >"$nl_dir/rollout-2026-09-05T00-00-00-nl.jsonl"
age "$nl_dir/rollout-2026-09-05T00-00-00-nl.jsonl" 30
run apply 14
if [ "$rc" = 2 ] && [ -e "$old_live" ] && [ -e "$nl_dir/rollout-2026-09-05T00-00-00-nl.jsonl" ] && [ ! -e "$old_arch" ]; then
  record_fixture_pass 'a line break in one path keeps that whole root (exit 2); the other root is still swept'
else
  record_fixture_failure 'line-break root kept' "rc=$rc out=$out"
fi

# --- a dangling root link is UNKNOWN, never absent ----------------------------------
seed
fake_lsof
rm -rf "$home/sessions"
ln -s "$fixture/does-not-exist" "$home/sessions"
run apply 14
rm -f "$home/sessions"
if [ "$rc" = 2 ] && grep -q 'symbolic link' <<<"$out"; then
  record_fixture_pass 'a dangling sessions link is reported UNKNOWN (exit 2), not skipped as absent'
else
  record_fixture_failure 'dangling root link' "rc=$rc out=$out"
fi

# --- lsof outside PATH is still found -----------------------------------------------
fallback=''
for c in /usr/sbin/lsof /usr/bin/lsof /bin/lsof; do [ -x "$c" ] && {
  fallback=$c
  break
}; done
if [ -n "$fallback" ]; then
  seed
  out=$(env -u CODEX_TRANSCRIPT_RETENTION_LSOF PATH="$fixture/emptybin:/usr/bin:/bin" \
    CODEX_TRANSCRIPT_RETENTION_HOME="$home" /bin/bash "$impl" dry-run 14 2>&1)
  rc=$?
  if ! grep -q 'open-file list could not be read' <<<"$out" && grep -q 'would remove=' <<<"$out"; then
    record_fixture_pass "lsof is resolved from ${fallback} when PATH does not hold it"
  else
    record_fixture_failure 'lsof fallback' "rc=$rc out=$out"
  fi
else
  record_fixture_pass 'lsof fallback: no lsof on this host, case not applicable'
fi

# --- usage errors ------------------------------------------------------------------
for args in 'apply 6' 'apply 0' 'apply 08x' 'apply 123456' 'delete 14'; do
  # shellcheck disable=SC2086 # Each case is two words on purpose.
  run $args
  if [ "$rc" = 2 ]; then record_fixture_pass "rejects: $args"; else record_fixture_failure "rejects: $args" "rc=$rc out=$out"; fi
done
seed
fake_lsof
run apply 014
if [ "$rc" = 0 ] && [ ! -e "$old_arch" ]; then
  record_fixture_pass 'a leading zero is read as decimal (014 = 14 days), not octal'
else
  record_fixture_failure 'leading zero decimal' "rc=$rc out=$out"
fi

# --- a transcript held open through another letter case is kept ---------------------
seed
# sed rather than ${var/…/…}: bash 3.2 (the macOS runner) keeps the backslashes an escaped
# slash needs in the replacement, so the spelling would never match.
fake_lsof "$(printf '%s' "$old_arch" | sed 's#/codex/#/Codex/#')"
run apply 14
if [ "$rc" = 0 ] && [ -e "$old_arch" ] && [ ! -e "$old_live" ] && grep -q 'kept_open=1' <<<"$out"; then
  record_fixture_pass 'an open path spelled in another case still reads as open and is kept'
else
  record_fixture_failure 'case-folded open path kept' "rc=$rc out=$out"
fi

# --- a size that cannot be read keeps the batch -------------------------------------
for mode in apply dry-run; do
  seed
  fake_lsof
  # Fail only the size reads (%z / %s), so the root identity read still works.
  printf '#!/bin/sh\ncase "$*" in *%%z*|*%%s*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v stat)" >"$bin/stat"
  chmod +x "$bin/stat"
  out=$(PATH="$bin:$PATH" CODEX_TRANSCRIPT_RETENTION_HOME="$home" CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" \
    bash "$impl" "$mode" 14 2>&1)
  rc=$?
  rm -f "$bin/stat"
  # dry-run sums the sizes of its whole list; apply reads each file's size before removing it,
  # so there each unmeasured file is kept and counted as a failed removal.
  if [ "$rc" = 2 ] && [ -e "$old_live" ] && [ -e "$old_arch" ] &&
    grep -qE 'sizes under|removed=0 .*failed=4 reclaimed=~0 MB' <<<"$out"; then
    record_fixture_pass "$mode: a failing size read exits 2 and removes nothing"
  else
    record_fixture_failure "$mode: size read fails closed" "rc=$rc out=$out"
  fi
done

# --- a batch that removes only some files still counts the bytes it freed -----------
seed
fake_lsof
ro_dir="$home/sessions/2026/09/ro"
mkdir -p "$ro_dir"
dd if=/dev/zero of="$old_live" bs=1048576 count=3 2>/dev/null
age "$old_live" 30
printf 'x\n' >"$ro_dir/rollout-2026-09-06T00-00-00-stuck.jsonl"
age "$ro_dir/rollout-2026-09-06T00-00-00-stuck.jsonl" 30
chmod a-w "$ro_dir"
run apply 14
chmod u+w "$ro_dir"
if [ "$rc" = 2 ] && [ ! -e "$old_live" ] && [ -e "$ro_dir/rollout-2026-09-06T00-00-00-stuck.jsonl" ] &&
  grep -q 'failed=1 reclaimed=~3 MB' <<<"$out"; then
  record_fixture_pass 'a partly failed batch exits 2 and still reports the ~3 MB it freed'
else
  record_fixture_failure 'partial batch bytes' "rc=$rc out=$out"
fi

# --- a root swapped for a link after the scan is never deleted through --------------
seed
decoy="$fixture/decoy"
rm -rf -- "$decoy" "$home/archived_sessions.real"
mkdir -p "$decoy"
decoy_file="$decoy/${old_arch##*/}"
printf 'x\n' >"$decoy_file"
age "$decoy_file" 30
fake_lsof
# split runs after a root is scanned and before its batches: when it splits
# archived_sessions/' list, swap that root for a link to the decoy.
real_split=$(command -v split)
cat >"$bin/split" <<SPLIT
#!/usr/bin/env bash
case "\$*" in
  *archived_sessions.batch.*)
    mv '$home/archived_sessions' '$home/archived_sessions.real'
    ln -s '$decoy' '$home/archived_sessions' ;;
esac
exec '$real_split' "\$@"
SPLIT
chmod +x "$bin/split"
out=$(PATH="$bin:$PATH" CODEX_TRANSCRIPT_RETENTION_HOME="$home" CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" \
  bash "$impl" apply 14 2>&1)
rc=$?
rm -f "$bin/split" "$home/archived_sessions"
mv "$home/archived_sessions.real" "$home/archived_sessions"
if [ "$rc" = 2 ] && [ -e "$decoy_file" ] && grep -q 'changed since it was scanned' <<<"$out"; then
  record_fixture_pass 'a root replaced by a link after its scan keeps the link target untouched and exits 2'
else
  record_fixture_failure 'swapped root pinned' "rc=$rc out=$out"
fi

# --- an unset home is UNKNOWN, never `/.codex` ---------------------------------------
out=$(env -u HOME -u CODEX_HOME -u CODEX_TRANSCRIPT_RETENTION_HOME \
  CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" bash "$impl" dry-run 14 2>&1)
rc=$?
if [ "$rc" = 2 ] && grep -q 'no Codex home is set' <<<"$out"; then
  record_fixture_pass 'no HOME, CODEX_HOME or override exits 2 instead of reading /.codex'
else
  record_fixture_failure 'unset home' "rc=$rc out=$out"
fi

# --- a home below a directory that cannot be searched is UNKNOWN, not absent ----------
locked="$fixture/locked"
mkdir -p "$locked/codex/archived_sessions"
chmod 000 "$locked"
out=$(CODEX_TRANSCRIPT_RETENTION_HOME="$locked/codex" CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" \
  bash "$impl" apply 14 2>&1)
rc=$?
chmod 700 "$locked"
if [ "$rc" = 2 ] && grep -q 'cannot be examined' <<<"$out"; then
  record_fixture_pass 'a home under an unsearchable directory exits 2 rather than "nothing to do"'
else
  record_fixture_failure 'unsearchable home' "rc=$rc out=$out"
fi

# --- no Codex home is a clean no-op -------------------------------------------------
out=$(CODEX_TRANSCRIPT_RETENTION_HOME="$fixture/absent" CODEX_TRANSCRIPT_RETENTION_LSOF="$bin/lsof" \
  bash "$impl" apply 14 2>&1)
rc=$?
if [ "$rc" = 0 ] && grep -q 'no Codex home' <<<"$out"; then
  record_fixture_pass 'a host without a Codex home exits 0 and says so'
else
  record_fixture_failure 'absent home' "rc=$rc out=$out"
fi

printf '\n%d passed, %d failed\n' "$pass" "$failures"
test_run_completed=1
[ "$failures" -eq 0 ]
