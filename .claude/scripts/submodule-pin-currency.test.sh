#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/guides/durable-memory.md .claude/scripts/contract-text.sh
# test-inputs: .claude/scripts/forge-read.sh .claude/scripts/hypothesis-id-reserve.sh
# test-inputs: .claude/scripts/hypothesis-id-reserve.test.sh .claude/scripts/lane-draft-count.sh
# test-inputs: .claude/scripts/lane-draft-count.test.sh
# test-inputs: .claude/skills/portfolio-maintenance/SKILL.md .github/workflows/ci.yaml AGENTS.md
# test-inputs: .claude/scripts/test-fixture-lib.shlib .claude/scripts/submodule-test-lib.shlib
# submodule-pin-currency.test.sh — RED/GREEN coverage for the submodule pin currency pre-flight.
#
# The defect this guards against is a FALSE CURRENT: a check that reports the pin is up to date when
# it is not sends a run off to build against a stale tree, which is the exact failure the script
# exists to prevent (#2891). So the assertions are weighted toward the two ways a false CURRENT can
# be manufactured — comparing the revision range in the wrong order, and resolving an uninitialised
# submodule to its PARENT repository — rather than toward the happy path.
#
# Fixtures are real git repositories built in a scratch dir: a submodule with its own history, a
# bare "origin" for it to fetch from, and a superproject pinning a chosen commit. Nothing depends on
# the network, the surrounding checkout, or wall-clock time.

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/submodule-pin-currency.sh"
[ -f "$SCRIPT" ] || {
  echo "FAIL: script not found at $SCRIPT" >&2
  exit 1
}

# shellcheck source=.claude/scripts/test-fixture-lib.shlib
source "$SCRIPT_DIR/test-fixture-lib.shlib" || exit 2
# shellcheck source=.claude/scripts/submodule-test-lib.shlib
source "$SCRIPT_DIR/submodule-test-lib.shlib" || exit 2

TMP=$(mktemp -d)
completed=0
trap 'test_fixture_exit "$?" "$TMP" "$completed" submodule-pin-currency.test.sh' EXIT

fails=0
asserts=0

# make_fixture <name> <count> <pin-index> [published-count] [path]
# Build the full local history once. To simulate an ahead pin, publish only a prefix and
# fetch the rest from the local product into the submodule, leaving origin/main behind.
make_fixture() {
  # Bash can clear errexit inside a command substitution.
  set -e
  local root="$TMP/$1" count=$2 pin_index=$3 published=${4:-$2} path=${5:-sub}
  local i pin tip
  mkdir -p "$root"
  git_q init -q "$root/product"
  for ((i = 1; i <= count; i++)); do
    echo "commit $i" >"$root/product/file.txt"
    git_q -C "$root/product" add file.txt
    git_q -C "$root/product" commit -q -m "c$i"
  done

  pin=$(git_q -C "$root/product" rev-parse "main~$((count - pin_index))")
  tip=$(git_q -C "$root/product" rev-parse "main~$((count - published))")
  git_q init -q --bare "$root/origin.git"
  git_q -C "$root/product" remote add origin "$root/origin.git"
  git_q -C "$root/product" push -q origin "$tip:refs/heads/main"

  git_q init -q "$root/super"
  # Permit local paths only for these disposable submodule operations.
  git_q -c protocol.file.allow=always -C "$root/super" submodule -q add "$root/origin.git" "$path"
  git_q -C "$root/super" -c protocol.file.allow=always submodule -q update --init "$path"
  if ((pin_index > published)); then
    git_q -C "$root/super/$path" fetch -q "$root/product" main
  fi
  git_q -C "$root/super/$path" checkout -q "$pin"
  git_q -C "$root/super" add .gitmodules "$path"
  git_q -C "$root/super" commit -q -m "pin $path at $pin"
  printf '%s\n' "$root/super"
}

# run_check <cwd> [args...] -> sets OUT and RC
run_check() {
  local cwd=$1
  shift
  set +e
  OUT=$(cd "$cwd" && "$SCRIPT" "$@" 2>&1)
  RC=$?
  set -e
}

expect_rc() {
  asserts=$((asserts + 1))
  [ "$RC" = "$1" ] || note_fail "$2 (expected exit $1, got $RC)
--- output ---
$OUT"
}

expect_match() {
  asserts=$((asserts + 1))
  grep -q -- "$1" <<<"$OUT" || note_fail "$2 (output lacks '$1')
--- output ---
$OUT"
}

# ------------------------------------------------------------------ BEHIND --
# The case that motivated the script: the pin is real, the submodule is healthy, and the product has
# simply moved on. Anything other than exit 1 here means a run would build on the stale tree.
super=$(make_fixture behind 5 2)
run_check "$super" sub
expect_rc 1 "a pin 3 commits behind must exit 1"
expect_match "BEHIND" "the behind verdict must be named"
expect_match "3 commit" "the exact distance must be reported"
expect_no_line "a behind pin must never print CURRENT" "CURRENT"

# The remedy has to be actionable, or the check is a nag: it must name the tip to branch from.
tip=$(git_q -C "$super/sub" rev-parse FETCH_HEAD)
expect_match "$tip" "the branch-from revision must be printed"
# ...and it must NOT tell the reader to change how pinned definitions are read.
expect_match "UNCHANGED" "the plugin-definition carve-out must be restated"

# ----------------------------------------------------------------- CURRENT --
# The complementary half. A guard that fires on a current pin would be turned off within a week.
super=$(make_fixture current 4 4)
run_check "$super" sub
expect_rc 0 "a pin at the tip must exit 0"
expect_match "CURRENT" "the current verdict must be named"
expect_no_line "a current pin must never print BEHIND" "BEHIND"

# A one-commit lag is still a lag — the boundary, where an off-by-one would hide a real drift.
super=$(make_fixture boundary 4 3)
run_check "$super" sub
expect_rc 1 "a pin 1 commit behind must exit 1"
expect_match "1 commit" "the single-commit distance must be reported"

# ------------------------------------------------- ORDER-OF-RANGE REGRESSION --
# `rev-list --count <tip>..<pin>` is 0 for a pin that is behind, so the reversed range yields a
# confident false CURRENT. This asserts the script does not merely exit non-zero, but reports the
# distance the CORRECT order produces — a reversed implementation would print 0 and exit 0 above.
super=$(make_fixture order 6 1)
run_check "$super" sub
expect_rc 1 "a pin 5 commits behind must exit 1"
expect_match "5 commit" "the distance must come from <pin>..<tip>, not the reverse"

# -------------------------------------------------------- UNPOPULATED SUBMODULE --
# The parent-resolution trap: `git -C <uninitialised path>` resolves UPWARD to the superproject, so
# a naive check compares the superproject against itself and reports CURRENT. Nothing has been
# verified in that case, so the only safe verdict is UNKNOWN.
super=$(make_fixture empty 4 2)
rm -rf "${super:?}/sub"
mkdir -p "$super/sub"
run_check "$super" sub
expect_rc 2 "an unpopulated submodule must exit 2"
expect_match "UNKNOWN" "the unknown verdict must be named"
# `expect_rc 2` alone cannot pin THIS check: with the isolation test removed the run still
# exits 2, because the later fetch fails inside the superproject it wrongly resolved to. The
# reason is therefore the assertion — it is what distinguishes the guard from its shadow.
expect_match "isolated working tree" "the parent-resolution trap must be named specifically"
expect_no_line "an unpopulated submodule must never read as CURRENT" "CURRENT"

# ------------------------------------------------------------------ UNKNOWN --
# A path that is not a tracked submodule at all. Same reasoning: no verdict is possible.
super=$(make_fixture untracked 3 2)
mkdir -p "$super/not-a-sub"
run_check "$super" not-a-sub
expect_rc 2 "a non-submodule path must exit 2"
# Same over-determination as the unpopulated case: with this check removed the isolation test
# downstream also yields 2, so only the reason distinguishes them.
expect_match "not a submodule path" "the tracked-submodule check must be named specifically"
expect_no_line "a non-submodule path must never read as CURRENT" "CURRENT"

# Usage errors are UNKNOWN too, never a pass.
run_check "$super"
expect_rc 2 "no argument must exit 2"
run_check "$super" sub --branch
expect_rc 2 "a --branch with no value must exit 2"

# A trailing slash names the same submodule — a path copied from shell completion must not be
# reported as untracked.
super=$(make_fixture slash 4 4)
run_check "$super" sub/
expect_rc 0 "a trailing slash must resolve to the same submodule"

# An explicit --branch that does not exist cannot be fetched: UNKNOWN, never CURRENT.
run_check "$super" sub --branch no-such-branch
expect_rc 2 "a branch that cannot be fetched must exit 2"
expect_no_line "a branch that cannot be fetched must never read as CURRENT" "CURRENT"

# -------------------------------------------------------------------- AHEAD --
# The third way to manufacture a false CURRENT, and the one a commit COUNT cannot see.
# `<pin>..<tip>` counts commits reachable from the tip but not the pin, so it is zero when the pin
# is the tip AND when the pin is AHEAD of it. Testing `behind -eq 0` alone therefore prints
# "CURRENT — the pin is the tip", which is simply false for an ahead pin: the gitlink carries work
# that is not on the default branch. Only SHA equality establishes CURRENT.
super=$(make_fixture ahead 5 5 2)
run_check "$super" sub
expect_no_line "a pin AHEAD of the branch tip must never read as CURRENT" "CURRENT"
expect_rc 2 "an ahead pin has no CURRENT/BEHIND verdict and must exit 2"
expect_match "AHEAD" "the ahead state must be named explicitly, not folded into UNKNOWN"
expect_match "3 commit" "the ahead distance must be reported from <tip>..<pin>"
expect_no_line "an ahead pin must never read as BEHIND" "BEHIND"

# ------------------------------------------- PATH QUOTING + SPLICE (BEHIND) --
# The BEHIND verdict emits a copy-paste `git -C <path> checkout -b ...`. The path comes from
# .gitmodules, so a bare %s emits a command that does something other than it appears to when the
# path carries a space or a special shell character. Assert the emitted path is quoted.
# A space alone only proves the path was wrapped in quotes. The hard case for a single-quote
# wrapper is a path containing a SINGLE QUOTE, which must be emitted as the '\''
# splice — a wrapper that merely adds outer quotes yields a command that no longer parses as the
# same word. The fixture path therefore carries BOTH a space and a quote.
SPACED="my 'sub"
super=$(make_fixture spaced 4 2 4 "$SPACED")
run_check "$super" "$SPACED"
expect_rc 1 "a spaced submodule path must still produce the BEHIND verdict"
expect_match "git -C" "the emitted command must name the branch-from command"

# Verify the full shell round trip so the assertion accepts equivalent quoting styles.
emitted_path=$(printf '%s\n' "$OUT" | sed -n "s/^  git -C \(.*\) checkout -b .*/\1/p")
asserts=$((asserts + 1))
if [ -n "$emitted_path" ] && [ "$(eval "printf '%s' $emitted_path")" = "$SPACED" ]; then
  :
else
  fails=$((fails + 1))
  echo "FAIL: the emitted path must re-read as the original through the shell (got [$emitted_path])"
fi

# ------------------------------------------------------------------ report --
completed=1
if [ "$fails" -ne 0 ]; then
  echo "submodule-pin-currency.test.sh: $fails failure(s) across $asserts assertion(s)" >&2
  exit 1
fi
echo "submodule-pin-currency.test.sh: all $asserts assertion(s) passed"
