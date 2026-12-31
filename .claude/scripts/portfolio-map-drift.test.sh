#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/portfolio-map-exclusions.tsv
# test-inputs: .claude/scripts/contract-text.sh .github/workflows/ci.yaml .gitmodules AGENTS.md
# portfolio-map-drift.test.sh — RED/GREEN coverage for the Portfolio map drift check (#2811).
#
# The defect this guards against is a FALSE CLEAN: a tracked devantler-tech submodule the Portfolio
# map does not list, reported as in scope. So most assertions are about ways a clean verdict could be
# manufactured: a repository named only outside the map section, an unrecognised URL spelling that is
# skipped instead of reported, an exclusion without a reason, and an exclusion that outlives its need.
# Fixtures are plain files in a scratch directory; nothing depends on the network or the checkout.

# The fixture texts quote Markdown code spans, so backticks inside single quotes are intentional.
# shellcheck disable=SC2016
set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/portfolio-map-drift.sh"
[ -f "$SCRIPT" ] || {
  echo "FAIL: script not found at $SCRIPT" >&2
  exit 1
}

TMP=$(mktemp -d)
# Bash 3.2 hands an EXIT trap $?=0 after a `set -u` abort, so reaching the end is the only way a
# zero status may leave this script.
finished=0
cleanup() {
  local rc=$?
  rm -rf "$TMP"
  if [ "$finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "portfolio-map-drift.test: aborted before finishing; reporting failure" >&2
    rc=1
  fi
  exit "$rc"
}
trap cleanup EXIT

fails=0
asserts=0
# note_fail records one failed assertion and keeps going, so one run reports every failure.
note_fail() {
  echo "FAIL: $1" >&2
  fails=$((fails + 1))
}

# mkroot <gitmodules-body> <agents-body> [exclusions-body] — build a fixture superproject; prints its dir.
# Each call gets its own directory: mkroot runs in a command substitution, so a counter incremented
# here would never reach the caller, and a reused directory leaks one case's exclusions into the next.
mkroot() {
  local dir
  dir=$(mktemp -d "$TMP/case.XXXXXX")
  mkdir -p "$dir/.claude"
  printf '%s\n' "$1" >"$dir/.gitmodules"
  printf '%s\n' "$2" >"$dir/AGENTS.md"
  if [ $# -ge 3 ]; then printf '%s\n' "$3" >"$dir/.claude/portfolio-map-exclusions.tsv"; fi
  printf '%s' "$dir"
}

# expect <name> <want-exit> <want-pattern|-> <dir> — run the check and assert exit code and output.
expect() {
  local name=$1 want=$2 pattern=$3 dir=$4 out rc
  asserts=$((asserts + 1))
  set +e
  out=$(bash "$SCRIPT" --root "$dir" 2>&1)
  rc=$?
  set -e
  if [ "$rc" -ne "$want" ]; then
    note_fail "$name: exit $rc, want $want. Output: $out"
    return
  fi
  if [ "$pattern" != "-" ] && ! grep -Eq -- "$pattern" <<<"$out"; then
    note_fail "$name: output lacks /$pattern/. Output: $out"
  fi
}

MODULES='[submodule "platform"]
	path = platform
	url = git@github.com:devantler-tech/platform.git
[submodule "applications/ksail"]
	path = applications/ksail
	url = https://github.com/devantler-tech/ksail
[submodule "github/personal/profile"]
	path = github/personal/profile
	url = git@github.com:devantler/devantler.git'

MAP_BOTH='# AGENTS.md

## Portfolio map

| Product | Repo | Path | Per-repo AGENTS.md |
|---|---|---|---|
| KSail | `devantler-tech/ksail` | `applications/ksail` | x |
| Platform | `devantler-tech/platform` (renamed) | `platform` | x |

## Stack map

| Building block | Good for | Owning repo |
|---|---|---|'

MAP_KSAIL_ONLY='## Portfolio map

| Product | Repo | Path | Per-repo AGENTS.md |
|---|---|---|---|
| KSail | `devantler-tech/ksail` | `applications/ksail` | x |

## Retired products

| Product | Repo | Path |
|---|---|---|
| Platform | `devantler-tech/platform` | `platform` |'

# GREEN: both devantler-tech submodules mapped (SSH with .git and HTTPS without it both parse);
# the submodule owned by another account is out of scope and must not be reported.
d=$(mkroot "$MODULES" "$MAP_BOTH")
expect "clean map" 0 'CLEAN \(2 devantler-tech submodules\)' "$d"
clean_out=$(bash "$SCRIPT" --root "$d")
if grep -q 'devantler/devantler\|profile' <<<"$clean_out"; then
  note_fail "another owner's submodule was checked"
fi
asserts=$((asserts + 1))

# RED: platform sits in the Repo column of a table in a LATER section, which must not count.
d=$(mkroot "$MODULES" "$MAP_KSAIL_ONLY")
expect "repo outside the map section" 1 '^MISSING platform \(platform\)' "$d"

# GitHub owners are case-insensitive: a mixed-case owner is still a tracked devantler-tech repo.
d=$(mkroot "$MODULES
[submodule \"docs-x\"]
	path = docs-x
	url = https://github.com/Devantler-Tech/docs-x.git" "$MAP_BOTH")
expect "mixed-case owner" 1 '^MISSING docs-x \(docs-x\)' "$d"

# An unrecognised URL spelling is UNKNOWN, never skipped.
d=$(mkroot "$MODULES
[submodule \"x\"]
	path = x
	url = ssh://git@example.com/devantler-tech/x.git" "$MAP_BOTH")
expect "unrecognised URL" 2 'UNKNOWN unrecognised submodule URL for x' "$d"

# No Portfolio map section at all is UNKNOWN, not "nothing mapped".
d=$(mkroot "$MODULES" '# AGENTS.md

## Stack map')
expect "no map section" 2 "UNKNOWN no '## Portfolio map' section" "$d"

# A deliberate exclusion with a reason clears a missing repository.
d=$(mkroot "$MODULES" "$MAP_KSAIL_ONLY" "$(printf 'platform\tretired from the portfolio')")
expect "reasoned exclusion" 0 '^EXCLUDED platform' "$d"

# An exclusion without a reason is not accepted.
d=$(mkroot "$MODULES" "$MAP_KSAIL_ONLY" 'platform')
expect "exclusion without reason" 2 'UNKNOWN exclusion row without a reason' "$d"

# A reason made only of whitespace is no reason either.
d=$(mkroot "$MODULES" "$MAP_KSAIL_ONLY" "$(printf 'platform\t   \t ')")
expect "whitespace-only reason" 2 'UNKNOWN exclusion row without a reason' "$d"

# An exclusion for a repository already in the map is stale.
d=$(mkroot "$MODULES" "$MAP_BOTH" "$(printf 'ksail\tno longer needed')")
expect "stale exclusion: already mapped" 1 '^STALE-EXCLUSION ksail is already in the Portfolio map' "$d"

# An exclusion for a repository that is not a tracked devantler-tech submodule is stale.
d=$(mkroot "$MODULES" "$MAP_BOTH" "$(printf 'devantler\tpersonal profile')")
expect "stale exclusion: not a submodule" 1 '^STALE-EXCLUSION devantler is not a tracked devantler-tech submodule' "$d"

# A mapped submodule whose Path column disagrees with .gitmodules is drift, not a clean row.
ksail_cell='| `applications/ksail` |'
moved_cell='| `applications/old-ksail` |'
empty_cell='| — |'
d=$(mkroot "$MODULES" "${MAP_BOTH//"$ksail_cell"/"$moved_cell"}")
expect "path mismatch" 1 '^PATH-MISMATCH ksail: the Portfolio map says applications/old-ksail, \.gitmodules says applications/ksail' "$d"

# A mapped submodule with no path in its Path column cannot be compared, so it is drift too.
d=$(mkroot "$MODULES" "${MAP_BOTH//"$ksail_cell"/"$empty_cell"}")
expect "path missing" 1 '^PATH-MISMATCH ksail: the Portfolio map says -, \.gitmodules says applications/ksail' "$d"

# The path comes from the submodule's own path key, not its section name, which is only a label.
d=$(mkroot '[submodule "ksail-label"]
	path = applications/ksail
	url = https://github.com/devantler-tech/ksail
[submodule "platform"]
	path = platform
	url = git@github.com:devantler-tech/platform.git' "$MAP_BOTH")
expect "section name differs from path" 0 'CLEAN \(2 devantler-tech submodules\)' "$d"

# A submodule with no path key cannot be compared, so the check reports UNKNOWN.
d=$(mkroot '[submodule "ksail"]
	url = https://github.com/devantler-tech/ksail' "$MAP_BOTH")
expect "submodule without a path" 2 'UNKNOWN submodule ksail has no path' "$d"

# A .gitmodules with no devantler-tech submodule is UNKNOWN, never a vacuous clean.
d=$(mkroot '[submodule "p"]
	path = p
	url = git@github.com:devantler/devantler.git' "$MAP_BOTH")
expect "no devantler-tech submodules" 2 'UNKNOWN no devantler-tech submodules' "$d"

# The map names products, not the census (monorepo#3055). A sweep built from the map silently
# skips an unmapped org repository and reports it clean, so the guide the map defers to must say the
# census is the live org list, and the map must still link to it. Each extraction fails closed: an
# empty section passes every substring check.
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
census_core=$(awk '/^## Portfolio map/{f=1;next} /^## /{f=0} f' "$REPO_ROOT/AGENTS.md" | tr '\n' ' ' | tr -s ' ')
census_guide=$(awk '/^> \*\*The census is the live org, not this table\.\*\*/{f=1} f&&/^$/{exit} f' \
  "$REPO_ROOT/.claude/guides/egress-and-privacy.md" | tr '\n' ' ' | tr -s ' ')
asserts=$((asserts + 1))
if [ -z "$census_core" ]; then
  note_fail "AGENTS.md has no Portfolio map section to check the census rule in"
elif [[ "$census_core" != *"egress-and-privacy.md#portfolio-scope--visibility-and-archived-repositories"* ]]; then
  note_fail "AGENTS.md Portfolio map no longer links the guide section that defines the census"
fi
asserts=$((asserts + 1))
if [ -z "$census_guide" ]; then
  note_fail "egress-and-privacy guide lost its 'The census is the live org' rule"
elif [[ "$census_guide" != *"inside every health, PR and issue census, whether or not it has a row here"* ]] ||
  [[ "$census_guide" != *"never from > this table"* && "$census_guide" != *"never from this table"* ]]; then
  note_fail "egress-and-privacy guide's census rule no longer requires sweeping the live org rather than the map"
fi

# The real repository must be clean: every tracked devantler-tech submodule is mapped or excluded.
asserts=$((asserts + 1))
if ! out=$(bash "$SCRIPT" 2>&1); then
  note_fail "the repository's own Portfolio map drifts: $out"
fi

if [ "$fails" -ne 0 ]; then
  echo "portfolio-map-drift.test: $fails of $asserts assertions FAILED" >&2
  exit 1
fi
finished=1
echo "portfolio-map-drift.test: all $asserts assertions passed"
