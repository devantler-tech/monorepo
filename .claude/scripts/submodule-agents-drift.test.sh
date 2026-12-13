#!/usr/bin/env bash
# test-inputs: .claude/submodule-agents-drift-exceptions.tsv .github/workflows/ci.yaml .gitmodules
# test-inputs: applications/** github/** homebrew-tap libraries/** platform templates/**
# submodule-agents-drift.test.sh — RED/GREEN coverage for the submodule AGENTS.md drift check (#2534).
#
# The defect this guards against is a FALSE CLEAN: a check that reports a pinned AGENTS.md is current
# while it still tells agents to follow a retired rule. So the assertions are weighted toward the ways
# a false clean is manufactured: a phrase the matcher misses (including one split by emphasis or a
# line break), an exception that silently outlives the pin it was written for, and an unreadable
# repository read as "nothing found". The one false-positive control that matters is the legitimate
# "legacy prefixes stay recognised" wording. The check also must never fetch from a destination a
# pull request could point it at, so unapproved URLs are asserted to be rejected before any fetch.
#
# Fixtures are real git repositories in a scratch dir: one bare "remote" per product under an owner
# directory (devantler-tech/ or devantler/), and a superproject whose gitlinks pin chosen commits.
# Local fixture remotes are only accepted behind --allow-local-urls. Nothing depends on the network,
# the surrounding checkout, or wall-clock time.

# The fixture texts quote Markdown code spans, so backticks inside single quotes are intentional.
# shellcheck disable=SC2016
set -euo pipefail
# Run every case as a Claude session does: with lazy fetching disabled in the environment. The
# helper's blobless fetch then depends on its own blob read removing the variable; without that,
# 24 of 62 assertions fail (monorepo#3878).
export GIT_NO_LAZY_FETCH=1

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/submodule-agents-drift.sh"
[ -f "$SCRIPT" ] || { echo "FAIL: script not found at $SCRIPT" >&2; exit 1; }

TMP=$(mktemp -d)
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$TMP"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "submodule-agents-drift.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT

fails=0
asserts=0
# note_fail records one failed assertion and keeps going, so one run reports every failure.
note_fail() { echo "FAIL: $1" >&2; fails=$(( fails + 1 )); }

# git_q runs git with fixture-stable identity and settings, so the host's config cannot change a result.
git_q() { git -c init.defaultBranch=main -c user.name=t -c user.email=t@e -c commit.gpgsign=false "$@"; }

# mkproduct <owner> <name> <agents-content|-> [<path>::<content>]... — build a product repo with one
# commit and a bare remote under $TMP/remotes/<owner>/<name>.git. Content "-" means the commit has no
# AGENTS.md. A commit with AGENTS.md also gets the CLAUDE.md shim `@AGENTS.md`. Each extra argument
# writes <path>; content "-" removes it and "->target" makes it a symbolic link. Prints the SHA.
mkproduct() {
  local owner=$1 name=$2 content=$3
  shift 3
  local work="$TMP/work/$owner/$name"
  local bare="$TMP/remotes/$owner/$name.git"
  local spec file body
  mkdir -p "$work" "$(dirname "$bare")"
  git_q init -q "$work"
  if [ "$content" = "-" ]; then
    printf 'readme\n' >"$work/README.md"
  else
    printf '%s\n' "$content" >"$work/AGENTS.md"
    printf '@AGENTS.md\n' >"$work/CLAUDE.md"
  fi
  for spec in "$@"; do
    file=${spec%%::*}
    body=${spec#*::}
    rm -f "$work/$file"
    case "$body" in
      -) ;;
      '->'*) ln -s "${body#->}" "$work/$file" ;;
      *) mkdir -p "$(dirname "$work/$file")" && printf '%s\n' "$body" >"$work/$file" ;;
    esac
  done
  git_q -C "$work" add -A
  git_q -C "$work" commit -q -m "init $name"
  git_q clone -q --bare "$work" "$bare"
  git_q -C "$bare" config uploadpack.allowFilter true
  git_q -C "$bare" config uploadpack.allowAnySHA1InWant true
  git_q -C "$work" rev-parse HEAD
}

# mksuper <name> <path=url=sha>... — a superproject pinning each path at sha, with .gitmodules urls.
mksuper() {
  local name=$1
  shift
  local super="$TMP/super/$name"
  mkdir -p "$super/.claude"
  git_q init -q "$super"
  : >"$super/.gitmodules"
  local spec sub url sha
  for spec in "$@"; do
    sub=${spec%%=*}
    url=${spec#*=}
    url=${url%=*}
    sha=${spec##*=}
    git_q -C "$super" config -f .gitmodules "submodule.$sub.path" "$sub"
    git_q -C "$super" config -f .gitmodules "submodule.$sub.url" "$url"
    git_q -C "$super" update-index --add --cacheinfo "160000,$sha,$sub"
  done
  git_q -C "$super" add .gitmodules
  git_q -C "$super" commit -q -m "pin submodules"
  printf '%s\n' "$super"
}

# run_check <super> [args...] — run the check with local fixture remotes allowed; sets OUT and RC.
run_check() {
  local super=$1
  shift
  set +e
  OUT=$(bash "$SCRIPT" --root "$super" --allow-local-urls "$@" 2>&1)
  RC=$?
  set -e
}

# run_check_strict <super> [args...] — run the check exactly as CI does, without --allow-local-urls.
run_check_strict() {
  local super=$1
  shift
  set +e
  OUT=$(bash "$SCRIPT" --root "$super" "$@" 2>&1)
  RC=$?
  set -e
}

# expect_rc asserts the exit status of the last run_check: 0 clean, 1 drift, 2 unknown.
expect_rc() {
  asserts=$(( asserts + 1 ))
  [ "$RC" -eq "$2" ] || note_fail "$1: expected exit $2, got $RC; output: $OUT"
}

# expect_line asserts the output has a line matching the given pattern.
expect_line() {
  asserts=$(( asserts + 1 ))
  grep -qE "$2" <<<"$OUT" || note_fail "$1: expected a line matching /$2/; output: $OUT"
}

# expect_no_line asserts the output has no line matching the given pattern.
expect_no_line() {
  asserts=$(( asserts + 1 ))
  if grep -qE "$2" <<<"$OUT"; then
    note_fail "$1: expected no line matching /$2/; output: $OUT"
  fi
}

CURRENT='These conventions guide the autonomous **Agentic Engineer** — and any agentic tool.
Begin agent output with `> 🤖 Generated by the Agentic Engineer`; the legacy `Daily AI Engineer` and
`Daily AI Assistant` prefixes stay recognised as agent output.'

# --- 1. A current file is CLEAN, and the legacy-recognised wording is not drift. ---------------
clean_sha=$(mkproduct devantler-tech clean "$CURRENT")
super=$(mksuper clean "apps/clean=$TMP/remotes/devantler-tech/clean.git=$clean_sha")
run_check "$super"
expect_rc "clean file" 0
expect_line "clean file" "^CLEAN apps/clean ${clean_sha:0:8}"
expect_no_line "clean file" "^DRIFT"

# A legacy prefix written as an emitted line but marked legacy in the same statement stays clean.
legacy_sha=$(mkproduct devantler-tech legacy-inline 'Output starts with `> 🤖 Generated by the Agentic Engineer` (the legacy `> 🤖 Generated by the Daily AI Engineer` form stays recognised).')
super=$(mksuper legacy "apps/legacy=$TMP/remotes/devantler-tech/legacy-inline.git=$legacy_sha")
run_check "$super"
expect_rc "legacy marked in the same statement" 0
expect_line "legacy marked in the same statement" "^CLEAN apps/legacy"

# --- 2. Each superseded claim is detected on its own: one fixture per phrase. -----------------
check_phrase() {
  local label=$1 text=$2 name=$3
  local sha super
  sha=$(mkproduct devantler-tech "$name" "$text")
  super=$(mksuper "$name" "apps/$name=$TMP/remotes/devantler-tech/$name.git=$sha")
  run_check "$super"
  expect_rc "phrase $label ($name)" 1
  expect_line "phrase $label ($name)" "^DRIFT apps/$name ${sha:0:8} .*$label"
}

check_phrase go-signal 'Ship a draft PR; the maintainer'"'"'s promotion to "ready" is the go-signal.' p-go-signal
check_phrase never-self-merge 'Never merge external PRs? No: never self-merge your own unreviewed drafts.' p-self-merge
check_phrase never-merge-external 'Drive trusted PRs to merge; never merge external PRs.' p-external
check_phrase old-role 'These conventions guide the autonomous **Daily AI Assistant** — and any agentic tool.' p-role-assistant
check_phrase old-role 'These conventions guide the autonomous **Daily AI Engineer** — and any agentic tool.' p-role-engineer
check_phrase old-prefix 'Begin every comment with `> 🤖 Generated by the Daily AI Engineer`.' p-prefix

# The old prefix is still drift when emphasis or a line break falls inside the phrase.
check_phrase old-prefix 'Begin every comment with `> 🤖 Generated by the **Daily AI Engineer**`.' p-prefix-emphasis
check_phrase old-prefix $'Begin every comment with `> 🤖 Generated by the Daily AI\nEngineer`.' p-prefix-reflow

# "legacy" only excuses the prefix inside the same statement, not anywhere earlier in the file.
check_phrase old-prefix 'The legacy handbook is archived and kept for reference only, long before any of the current rules were written down in this repository. Begin every comment with `> 🤖 Generated by the Daily AI Engineer`.' p-prefix-far-legacy

# --- 3. A repository without AGENTS.md is reported, not failed. -------------------------------
none_sha=$(mkproduct devantler-tech noagents -)
super=$(mksuper noagents "apps/noagents=$TMP/remotes/devantler-tech/noagents.git=$none_sha")
run_check "$super"
expect_rc "no AGENTS.md" 0
expect_line "no AGENTS.md" "^NO-AGENTS-MD apps/noagents"

# --- 4. Submodules outside devantler-tech are out of scope, even with drift. ------------------
personal_sha=$(mkproduct devantler personal 'the maintainer'"'"'s promotion to ready is the go-signal')
super=$(mksuper personal "github/personal=$TMP/remotes/devantler/personal.git=$personal_sha")
run_check "$super"
expect_rc "out of scope" 0
expect_line "out of scope" "^OUT-OF-SCOPE github/personal"
expect_no_line "out of scope" "^DRIFT"

# Another GitHub owner is out of scope without any fetch (this fixture is never reachable).
ghost_pin=$(printf '%040d' 11)
super=$(mksuper otherowner "github/profile=git@github.com:devantler/devantler.git=$ghost_pin")
run_check_strict "$super"
expect_rc "another github owner" 0
expect_line "another github owner" "^OUT-OF-SCOPE github/profile"

# --- 5. Exceptions: exact revision only, and stale rows fail. ---------------------------------
drift_sha=$(mkproduct devantler-tech lagging 'never merge external PRs')
super=$(mksuper excepted "apps/lagging=$TMP/remotes/devantler-tech/lagging.git=$drift_sha")
printf '# path\trevision\treason\napps/lagging\t%s\tpin predates the fix on main\n' "$drift_sha" >"$super/.claude/submodule-agents-drift-exceptions.tsv"
run_check "$super"
expect_rc "exception at the exact pin" 0
expect_line "exception at the exact pin" "^EXCEPTED apps/lagging ${drift_sha:0:8}"
expect_no_line "exception at the exact pin" "^DRIFT"

other_sha=$(printf '%040d' 7)
printf 'apps/lagging\t%s\tan older pin\n' "$other_sha" >"$super/.claude/submodule-agents-drift-exceptions.tsv"
run_check "$super"
expect_rc "exception for a different revision" 1
expect_line "exception for a different revision" "^STALE-EXCEPTION apps/lagging"
expect_line "exception for a different revision" "^DRIFT apps/lagging"

printf 'apps/lagging\t%s\tpin predates the fix\napps/gone\t%s\tno longer pinned\n' "$drift_sha" "$other_sha" >"$super/.claude/submodule-agents-drift-exceptions.tsv"
run_check "$super"
expect_rc "exception for a path that is not pinned" 1
expect_line "exception for a path that is not pinned" "^STALE-EXCEPTION apps/gone"

# --- 6. Unreadable repositories are UNKNOWN unless excepted at their exact pin. ---------------
ghost_sha=$(printf '%040d' 42)
super=$(mksuper unreadable "apps/ghost=$TMP/remotes/devantler-tech/ghost.git=$ghost_sha")
run_check "$super"
expect_rc "unreadable repository" 2
expect_line "unreadable repository" "^UNKNOWN apps/ghost"

printf 'apps/ghost\t%s\tprivate repository; not readable anonymously\n' "$ghost_sha" >"$super/.claude/submodule-agents-drift-exceptions.tsv"
run_check "$super"
expect_rc "unreadable but excepted" 0
expect_line "unreadable but excepted" "^EXCEPTED apps/ghost"

# A pinned revision the remote does not have is also UNKNOWN, never CLEAN.
super=$(mksuper missingpin "apps/clean=$TMP/remotes/devantler-tech/clean.git=$ghost_sha")
run_check "$super"
expect_rc "pin missing on the remote" 2
expect_line "pin missing on the remote" "^UNKNOWN apps/clean"
expect_no_line "pin missing on the remote" "^CLEAN"

# --- 7. Only the approved GitHub owner is ever fetched; anything else is rejected first. -----
super=$(mksuper lookalike "apps/lookalike=https://attacker.example/devantler-tech/lookalike.git=$ghost_sha")
run_check_strict "$super"
expect_rc "lookalike host" 2
expect_line "lookalike host" "^UNKNOWN apps/lookalike .*unapproved"

super=$(mksuper loopback "apps/loopback=http://127.0.0.1/devantler-tech/loopback.git=$ghost_sha")
run_check_strict "$super"
expect_rc "loopback http url" 2
expect_line "loopback http url" "^UNKNOWN apps/loopback .*unapproved"

# Repository names may legitimately start with a dot (.github); only a dots-only name is refused.
super=$(mksuper dotted "github/personal-github=git@github.com:devantler/.github.git=$ghost_pin")
run_check_strict "$super"
expect_rc "dot-prefixed repository of another owner" 0
expect_line "dot-prefixed repository of another owner" "^OUT-OF-SCOPE github/personal-github"

super=$(mksuper dotsonly "apps/dots=https://github.com/devantler-tech/...git=$ghost_pin")
run_check_strict "$super"
expect_rc "dots-only repository name" 2
expect_line "dots-only repository name" "^UNKNOWN apps/dots .*unapproved"

super=$(mksuper localstrict "apps/clean=$TMP/remotes/devantler-tech/clean.git=$clean_sha")
run_check_strict "$super"
expect_rc "local path without --allow-local-urls" 2
expect_line "local path without --allow-local-urls" "^UNKNOWN apps/clean .*unapproved"
expect_no_line "local path without --allow-local-urls" "^CLEAN"

# --- 8. A malformed exceptions file is UNKNOWN, never ignored. --------------------------------
super=$(mksuper malformed "apps/clean=$TMP/remotes/devantler-tech/clean.git=$clean_sha")
printf 'apps/clean\tabc123\tshort revision\n' >"$super/.claude/submodule-agents-drift-exceptions.tsv"
run_check "$super"
expect_rc "short revision in exceptions" 2

printf 'apps/clean\t%s\n' "$clean_sha" >"$super/.claude/submodule-agents-drift-exceptions.tsv"
run_check "$super"
expect_rc "missing reason in exceptions" 2

# --- 9. Enumeration failure is UNKNOWN. -------------------------------------------------------
mkdir -p "$TMP/not-a-repo"
run_check "$TMP/not-a-repo"
expect_rc "not a git repository" 2

# --- 10. SSH GitHub URLs are rewritten to anonymous HTTPS; other URLs pass through. -----------
set +e
resolved=$(bash "$SCRIPT" --resolve-url git@github.com:devantler-tech/ksail.git 2>&1)
set -e
asserts=$(( asserts + 1 ))
[ "$resolved" = "https://github.com/devantler-tech/ksail.git" ] || note_fail "ssh url rewrite: got '$resolved'"

set +e
resolved=$(bash "$SCRIPT" --resolve-url /srv/remotes/devantler-tech/x.git 2>&1)
set -e
asserts=$(( asserts + 1 ))
[ "$resolved" = "/srv/remotes/devantler-tech/x.git" ] || note_fail "local url passthrough: got '$resolved'"

# --- 11. Redirects are never followed, on the fetch or on the lazy blob read. -----------------
# An approved GitHub URL could redirect to another owner's repository, and the blob read can fetch
# lazily from the same remote. File-transport fixtures cannot issue HTTP redirects, so the guard is
# asserted on the script: both remote git commands must refuse redirects.
redirect_guards=$(grep -c -- '-c http.followRedirects=false' "$SCRIPT" || true)
asserts=$(( asserts + 1 ))
[ "$redirect_guards" -ge 2 ] ||
  note_fail "redirect guard: expected http.followRedirects=false on the fetch and the blob read, found $redirect_guards"

# --- 12. Every tool must be able to load the instructions whole (#5356). ----------------------
# filler <bytes> prints text that mkproduct writes as a file of exactly <bytes> bytes.
filler() { head -c "$(( $1 - 1 ))" /dev/zero | tr '\0' 'x'; }

# check_load <label> <name> <want-rc> <want-line> <agents-content> [<path>::<content>]...
check_load() {
  local label=$1 name=$2 want_rc=$3 want=$4 content=$5
  shift 5
  local sha super
  sha=$(mkproduct devantler-tech "$name" "$content" "$@")
  super=$(mksuper "$name" "apps/$name=$TMP/remotes/devantler-tech/$name.git=$sha")
  run_check "$super"
  expect_rc "$label" "$want_rc"
  expect_line "$label" "$want"
}

check_load "no CLAUDE.md" l-noshim 1 '^DRIFT apps/l-noshim [0-9a-f]{8} no-claude-shim$' "$CURRENT" 'CLAUDE.md::-'
check_load "CLAUDE.md that never imports AGENTS.md" l-noimport 1 '^DRIFT apps/l-noimport .*no-claude-shim' \
  "$CURRENT" 'CLAUDE.md::Read AGENTS.md first.'
check_load "CLAUDE.md importing AGENTS.md among other lines" l-richshim 0 '^CLEAN apps/l-richshim' \
  "$CURRENT" $'CLAUDE.md::# Claude\n\n@AGENTS.md\n\nUse the Monitor tool to wait.'
check_load "CLAUDE.md importing AGENTS.md inside a sentence" l-inline 0 '^CLEAN apps/l-inline' \
  "$CURRENT" 'CLAUDE.md::Follow @AGENTS.md before you start.'
check_load "CLAUDE.md importing ./AGENTS.md" l-dotimport 0 '^CLEAN apps/l-dotimport' "$CURRENT" 'CLAUDE.md::@./AGENTS.md'
# Claude Code does not evaluate imports inside code blocks or code spans, so an example is not a load.
check_load "CLAUDE.md whose only import is in a fenced example" l-fenced 1 '^DRIFT apps/l-fenced .*no-claude-shim' \
  "$CURRENT" $'CLAUDE.md::Write the shim like this:\n\n```\n@AGENTS.md\n```'
check_load "CLAUDE.md whose only import is in a code span" l-span 1 '^DRIFT apps/l-span .*no-claude-shim' \
  "$CURRENT" 'CLAUDE.md::Put `@AGENTS.md` in the shim.'
# A code span closes on a backtick run as long as its opener, possibly on a later line of the paragraph.
check_load "CLAUDE.md whose only import is in a double-backtick span" l-dblspan 1 \
  '^DRIFT apps/l-dblspan .*no-claude-shim' "$CURRENT" 'CLAUDE.md::Put `` @AGENTS.md `` in the shim.'
check_load "CLAUDE.md whose only import is in a span across lines" l-multispan 1 \
  '^DRIFT apps/l-multispan .*no-claude-shim' "$CURRENT" $'CLAUDE.md::Put `\n@AGENTS.md\n` in the shim.'
check_load "CLAUDE.md importing after an unmatched backtick" l-lonetick 0 '^CLEAN apps/l-lonetick' \
  "$CURRENT" 'CLAUDE.md::A lone ` tick, then @AGENTS.md'
check_load "CLAUDE.md importing after a closed fence" l-afterfence 0 '^CLEAN apps/l-afterfence' \
  "$CURRENT" $'CLAUDE.md::~~~\nexample\n~~~\n@AGENTS.md'
# A fence closes only on a run of its own character at least as long as the one that opened it.
check_load "CLAUDE.md whose import follows a shorter fence inside a long one" l-longfence 1 \
  '^DRIFT apps/l-longfence .*no-claude-shim' "$CURRENT" $'CLAUDE.md::````\n```\n@AGENTS.md\n````'
check_load "CLAUDE.md importing after a closed long fence" l-afterlong 0 '^CLEAN apps/l-afterlong' \
  "$CURRENT" $'CLAUDE.md::````\n```\n````\n@AGENTS.md'
check_load "CLAUDE.md symlinked to AGENTS.md" l-symlink 0 '^CLEAN apps/l-symlink' "$CURRENT" 'CLAUDE.md::->AGENTS.md'
check_load "CLAUDE.md symlinked to ./AGENTS.md" l-dotlink 0 '^CLEAN apps/l-dotlink' "$CURRENT" 'CLAUDE.md::->./AGENTS.md'
check_load "CLAUDE.md symlinked elsewhere" l-badlink 1 '^DRIFT apps/l-badlink .*no-claude-shim' \
  "$CURRENT" 'CLAUDE.md::->README.md' 'README.md::readme'

check_load "root AGENTS.md at exactly 32 KiB" l-at-limit 0 '^CLEAN apps/l-at-limit' "$(filler 32768)"
check_load "root AGENTS.md one byte over 32 KiB" l-over 1 '^DRIFT apps/l-over [0-9a-f]{8} over-codex-limit$' "$(filler 32769)"

# Codex adds every AGENTS.md from the root down, so each nested file is judged with its ancestors.
check_load "nested chain within 32 KiB" l-chain-ok 0 '^CLEAN apps/l-chain-ok' \
  "$(filler 20000)" "server/AGENTS.md::$(filler 12768)"
check_load "nested chain over 32 KiB" l-chain-over 1 '^DRIFT apps/l-chain-over [0-9a-f]{8} over-codex-limit:server/AGENTS.md$' \
  "$(filler 20000)" "server/AGENTS.md::$(filler 12769)"
check_load "deep chain over only at its deepest file" l-deep 1 '^DRIFT apps/l-deep [0-9a-f]{8} over-codex-limit:a/b/AGENTS.md$' \
  "$(filler 16000)" "a/AGENTS.md::$(filler 10000)" "a/b/AGENTS.md::$(filler 8000)"
check_load "a sibling's file is not in another file's chain" l-siblings 0 '^CLEAN apps/l-siblings' \
  "$(filler 16000)" "a/AGENTS.md::$(filler 16000)" "b/AGENTS.md::$(filler 16000)"

# A retired phrase and a load problem are both reported on the one line.
check_load "phrase drift and a missing shim together" l-both 1 '^DRIFT apps/l-both [0-9a-f]{8} never-merge-external no-claude-shim$' \
  'Drive trusted PRs to merge; never merge external PRs.' 'CLAUDE.md::-'

if [ "$fails" -gt 0 ]; then
  echo "submodule-agents-drift.test.sh: $fails of $asserts assertions FAILED" >&2
  exit 1
fi

echo "submodule-agents-drift.test.sh: all $asserts assertions passed"
completed=1
