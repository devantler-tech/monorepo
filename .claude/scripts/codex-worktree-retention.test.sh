#!/usr/bin/env bash
# test-inputs: .claude/scripts/codex-evidence-retention.sh .claude/scripts/codex-evidence-retention.test.sh
# test-inputs: .claude/scripts/build-cache-reclaim.sh .claude/scripts/build-cache-reclaim.test.sh
# test-inputs: .claude/scripts/cleanup-trap-census-go/go.mod
# test-inputs: .claude/scripts/codex-transcript-retention.sh
# test-inputs: .claude/scripts/codex-transcript-retention.test.sh .github/workflows/ci.yaml
# Tests for codex-worktree-retention.sh (monorepo#4329).
#
# The helper DELETES, so every case is a safety property proved by ablation: each kept fixture
# differs from a removable one in exactly one dimension (age, an open file, uncommitted work,
# an unpushed commit, an open pull request, ownership of the answer), so a helper that removed
# everything could not pass. Every case runs against a fixture Codex home with stub lsof and gh;
# none reads the real ~/.codex of the machine running the suite.
set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
impl="${script_dir}/codex-worktree-retention.sh"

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

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

home="${tmp}/codex"
root="${home}/worktrees"
bin="${tmp}/bin"
mkdir -p "$root" "$bin" || exit 2
stamp=$(date -v-30d +%Y%m%d%H%M 2>/dev/null || date -d '30 days ago' +%Y%m%d%H%M)

# age <path> makes everything at or below <path> look 30 days old (links included, not followed).
age() { find "$1" -exec touch -h -t "$stamp" {} + 2>/dev/null; }

# Stub lsof: prints `n<path>` for every line of $bin/open, or fails when $bin/lsof-fail exists.
cat >"${bin}/lsof" <<EOF
#!/bin/sh
[ -e '${bin}/lsof-fail' ] && exit 1
printf 'p1\nn/dev/null\n'
[ -f '${bin}/open' ] && sed 's/^/n/' '${bin}/open'
exit 0
EOF
# Stub gh: answers `pr list ... --head <branch>` with 1 for branches listed in $bin/prs, 0
# otherwise, or fails when $bin/gh-fail exists.
cat >"${bin}/gh" <<EOF
#!/bin/sh
[ -e '${bin}/gh-fail' ] && exit 1
branch=''
while [ \$# -gt 0 ]; do [ "\$1" = --head ] && branch=\$2; shift; done
if [ -n "\$branch" ] && [ -f '${bin}/prs' ] && grep -qxF "\$branch" '${bin}/prs'; then echo 1; else echo 0; fi
EOF
chmod +x "${bin}/lsof" "${bin}/gh"

run() {
  CODEX_WORKTREE_RETENTION_HOME="$home" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
    CODEX_WORKTREE_RETENTION_GH="${bin}/gh" bash "$impl" "$@" 2>&1
}

# A remote and a helper that makes a clean clone of it inside a task folder.
remote="${tmp}/remote.git"
git init -q --bare -b main "$remote" || exit 2
seed="${tmp}/seed"
git init -q -b main "$seed" && printf 'readme\n' >"$seed/README" && git -C "$seed" add README &&
  git -C "$seed" commit -q -m init &&
  git -C "$seed" remote add origin "$remote" && git -C "$seed" push -q origin main || exit 2
git -C "$seed" remote set-url origin "https://github.com/devantler-tech/fixture.git" || exit 2
# clone_into <task> clones the remote into <task>/repo, with a GitHub origin the gh stub can name.
clone_into() {
  mkdir -p "$1" && git clone -q "$remote" "$1/repo" &&
    git -C "$1/repo" remote set-url origin "https://github.com/devantler-tech/fixture.git"
}

idle="${root}/idle"         # no checkout, nothing recent: removed
young="${root}/young"       # a file written now: kept
held="${root}/held"         # a process uses it: kept
clean="${root}/clean"       # a clean clone fully on the remote: removed
dirty="${root}/dirty"       # an uncommitted change: kept
ahead="${root}/ahead"       # a commit no remote has: kept
open_pr="${root}/open-pr"   # on the branch of an open pull request: kept
codex_noise="${root}/noise" # only Codex's own .codex/ tool folder untracked: removed
side="${root}/side"         # unpushed work on a branch that is not checked out: kept
stashed="${root}/stashed"   # work only in a stash: kept
hidden="${root}/hidden"     # an untracked file hidden by status.showUntrackedFiles=no: kept
assumed="${root}/assumed"   # an edit hidden by assume-unchanged: kept
locked="${root}/locked"     # a linked worktree protected by git worktree lock: kept
anchor="${root}/anchor"     # a clean clone whose repository holds a worktree in another folder: kept
borrower="${root}/borrower" # that linked worktree, with a commit no remote has: kept
mkdir -p "$idle/sub" "$young" "$held" || exit 2
printf 'x\n' >"$idle/sub/file"
printf 'x\n' >"$young/old" && printf 'x\n' >"$held/file"
clone_into "$clean" && clone_into "$dirty" && clone_into "$ahead" && clone_into "$open_pr" &&
  clone_into "$codex_noise" || exit 2
printf 'change\n' >"$dirty/repo/new-file"
git -C "$ahead/repo" commit -q --allow-empty -m local || exit 2
git -C "$open_pr/repo" switch -q -c codex/feature-1 || exit 2
git -C "$open_pr/repo" update-ref refs/remotes/origin/codex/feature-1 HEAD || exit 2
mkdir -p "$codex_noise/repo/.codex" && printf 'x\n' >"$codex_noise/repo/.codex/state"
clone_into "$side" && clone_into "$stashed" && clone_into "$hidden" && clone_into "$assumed" || exit 2
git -C "$side/repo" switch -q -c side && git -C "$side/repo" commit -q --allow-empty -m side &&
  git -C "$side/repo" switch -q main || exit 2
printf 'edit\n' >>"$stashed/repo/README" && git -C "$stashed/repo" stash -q || exit 2
git -C "$hidden/repo" config status.showUntrackedFiles no && printf 'x\n' >"$hidden/repo/authored" || exit 2
git -C "$assumed/repo" update-index --assume-unchanged README && printf 'edit\n' >>"$assumed/repo/README" || exit 2
lock_repo="${tmp}/lock-main"
git clone -q "$remote" "$lock_repo" && mkdir -p "$locked" &&
  git -C "$lock_repo" worktree add -q --detach "$locked/repo" main &&
  git -C "$lock_repo" worktree lock "$locked/repo" || exit 2
clone_into "$anchor" && mkdir -p "$borrower" &&
  git -C "$anchor/repo" worktree add -q --detach "$borrower/repo" main &&
  git -C "$borrower/repo" commit -q --allow-empty -m borrowed || exit 2
printf 'codex/feature-1\n' >"${bin}/prs"
printf '%s\n' "$held" >"${bin}/open"
kept_work_dirs="$dirty $ahead $open_pr $side $stashed $hidden $assumed $locked $anchor $borrower"
# shellcheck disable=SC2086 # A fixed list of paths without spaces.
for d in "$idle" "$young" "$held" "$clean" "$codex_noise" $kept_work_dirs; do age "$d"; done
printf 'x\n' >"$young/new"

# 1. A dry run reports exactly the removable folders and deletes nothing.
out=$(run dry-run)
rc=$?
[ "$rc" -eq 0 ] || fail "1: a clean dry run exited ${rc}: $out"
for d in "$idle" "$young" "$held" "$clean" "$dirty" "$ahead" "$open_pr" "$codex_noise"; do
  [ -d "$d" ] || fail "1: a dry run removed ${d}"
done
grep -qF 'would remove=3 ' <<<"$out" || fail "1: the dry run did not count three removable folders: $out"
for d in "$idle" "$clean" "$codex_noise"; do
  grep -qF "would remove ${d} " <<<"$out" || fail "1: the dry run did not name ${d}: $out"
done
grep -qF "kept ${held}: a process is using it" <<<"$out" || fail "1: the held folder was not named as in use: $out"
grep -qF "kept ${dirty}: uncommitted changes" <<<"$out" || fail "1: the dirty clone was not named: $out"
grep -qF "kept ${ahead}: unpushed commits" <<<"$out" || fail "1: the unpushed clone was not named: $out"
grep -qF "kept ${open_pr}: open pull request on codex/feature-1" <<<"$out" ||
  fail "1: the open pull request clone was not named: $out"
for pair in "$side|unpushed commits" "$stashed|a stash" "$hidden|uncommitted changes" \
  "$assumed|paths hidden from status" "$locked|locked worktree" \
  "$anchor|repository of a worktree outside the folder" "$borrower|unpushed commits"; do
  grep -qF "kept ${pair%%|*}: ${pair#*|}" <<<"$out" || fail "1: ${pair%%|*} was not kept as ${pair#*|}: $out"
done
[ "$failures" -eq 0 ] && ok '1: a dry run names every decision and removes nothing'

# 2. The checks themselves must not write: a dry run leaves an old clone old.
out=$(run dry-run)
grep -qF "would remove ${clean} " <<<"$out" || fail "2: a first dry run made the clean clone look recent: $out"

# 3. A failed open-file list removes nothing and is UNKNOWN.
: >"${bin}/lsof-fail"
out=$(run apply)
rc=$?
rm -f "${bin}/lsof-fail"
[ "$rc" -eq 2 ] || fail "3: an unreadable open-file list exited ${rc}, not 2: $out"
[ -d "$idle" ] && [ -d "$clean" ] || fail '3: a folder was removed although the open-file list failed'

# 4. A failed pull-request lookup keeps the folder whose branch it could not check, and is UNKNOWN.
: >"${bin}/gh-fail"
out=$(run dry-run)
rc=$?
rm -f "${bin}/gh-fail"
[ "$rc" -eq 2 ] || fail "4: a failed pull-request lookup exited ${rc}, not 2: $out"
grep -qF "UNKNOWN: a checkout under ${open_pr} could not be judged; kept" <<<"$out" ||
  fail "4: the folder with an unchecked branch was not kept as UNKNOWN: $out"

# 5. Usage errors: a window under 24 hours or not a whole number of days or hours, a bad mode,
#    and a root that is a symbolic link. None of them may delete anything.
for bad in 23h 0 0h h 1d 2x -1 24H 123456h; do
  out=$(run apply "$bad")
  [ $? -eq 2 ] || fail "5: the window '${bad}' was not refused: $out"
done
[ -d "$idle" ] && [ -d "$clean" ] || fail '5: a refused window still removed a folder'
run remove >/dev/null
[ $? -eq 2 ] || fail '5: an unknown mode was not refused'
linked="${tmp}/linked-home"
mkdir -p "$linked" && ln -s "$root" "${linked}/worktrees"
out=$(CODEX_WORKTREE_RETENTION_HOME="$linked" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" bash "$impl" apply 2>&1)
[ $? -eq 2 ] || fail "5: a symbolic-link worktrees root was not refused: $out"
[ -d "$idle" ] || fail '5: a folder was removed through a symbolic-link root'

# 6. A task folder that is a symbolic link is never followed or removed.
target="${tmp}/elsewhere"
mkdir -p "$target" && printf 'x\n' >"$target/file" && age "$target"
ln -s "$target" "${root}/link"
touch -h -t "$stamp" "${root}/link"

# 7. Apply removes exactly the removable folders, and prunes a removed git worktree's registration.
wt_repo="${tmp}/wt-main"
git clone -q "$remote" "$wt_repo" || exit 2
wt="${root}/registered/repo"
mkdir -p "${root}/registered" && git -C "$wt_repo" worktree add -q --detach "$wt" main || exit 2
# Its index, HEAD and reflog live in the repository, outside the folder: old too (case 10 keeps
# one that is not).
age "${root}/registered" && age "${wt_repo}/.git/worktrees"
out=$(run apply)
rc=$?
[ "$rc" -eq 0 ] || fail "7: a clean apply exited ${rc}: $out"
for d in "$idle" "$clean" "$codex_noise" "${root}/registered"; do
  [ -e "$d" ] && fail "7: apply kept the removable ${d}: $out"
done
# shellcheck disable=SC2086 # A fixed list of paths without spaces.
for d in "$young" "$held" $kept_work_dirs; do
  [ -d "$d" ] || fail "7: apply removed the kept ${d}"
done
[ -L "${root}/link" ] && [ -f "$target/file" ] || fail '7: a symbolic-link task folder or its target was touched'
wt_list=$(git -C "$wt_repo" worktree list --porcelain) || fail '7: the worktree list could not be read'
grep -qF "$wt" <<<"$wt_list" && fail "7: the removed worktree is still registered in its repository"
grep -qF 'removed=4 ' <<<"$out" || fail "7: apply did not count four removals: $out"

# 8. No Codex worktrees at all is a clean no-op.
out=$(CODEX_WORKTREE_RETENTION_HOME="${tmp}/no-codex" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" bash "$impl" apply 2>&1)
[ $? -eq 0 ] && grep -qF 'no Codex worktrees at ' <<<"$out" || fail "8: a missing root was not a clean no-op: $out"

# 9. With no gh on PATH (as under the LaunchAgent that runs the clean-up), gh is found where
# Homebrew installs it, so a checkout on a branch is judged instead of staying UNKNOWN
# (monorepo#5197). The fixed folders are swapped for fixture ones in a copy, and PATH holds every
# system tool except gh.
tools="${tmp}/tools"
mkdir -p "$tools" "${tmp}/brew" "${tmp}/local"
for t in /bin/* /usr/bin/*; do
  [ "${t##*/}" = gh ] || ln -sf "$t" "${tools}/${t##*/}"
done
for t in git bash; do ln -sf "$(command -v "$t")" "${tools}/${t}"; done
(
  PATH=$tools
  command -v gh >/dev/null 2>&1
) && fail '9: the fixture PATH still holds gh'
copy="${tmp}/retention-copy.sh"
sed -e "s#/opt/homebrew/bin/gh#${tmp}/brew/gh#" -e "s#/usr/local/bin/gh#${tmp}/local/gh#" "$impl" >"$copy"
grep -qF "${tmp}/brew/gh ${tmp}/local/gh" "$copy" || fail '9: the fallback folders were not swapped'
home9="${tmp}/home9"
run9() {
  env -u CODEX_WORKTREE_RETENTION_GH PATH="$tools" CODEX_WORKTREE_RETENTION_HOME="$home9" \
    CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" "$@" bash "$copy" apply 2>&1
}
fixture9() {
  rm -rf "$home9"
  mkdir -p "${home9}/worktrees/branch"
  git clone -q "$remote" "${home9}/worktrees/branch/repo" || exit 2
  git -C "${home9}/worktrees/branch/repo" remote set-url origin https://github.com/devantler-tech/example.git
  age "${home9}/worktrees/branch"
}
kept9() {
  fixture9
  out=$(run9 "${@:2}")
  [ $? -eq 2 ] && [ -d "${home9}/worktrees/branch" ] && grep -qF 'could not be judged; kept' <<<"$out" ||
    fail "9: $1 did not keep the folder as UNKNOWN: $out"
}
kept9 'no gh anywhere'
for where in brew local; do
  cp "${bin}/gh" "${tmp}/${where}/gh"
  # An explicit override that cannot run is never replaced by another gh.
  kept9 "an unusable override beside ${where}/gh" CODEX_WORKTREE_RETENTION_GH="${tmp}/missing-gh"
  fixture9
  out=$(run9)
  [ $? -eq 0 ] && [ ! -e "${home9}/worktrees/branch" ] || fail "9: gh in ${where} was not used: $out"
  rm -f "${tmp}/${where}/gh"
done
# A gh on PATH is still used when neither fixed folder holds one.
mkdir -p "${tmp}/pathgh"
cp "${bin}/gh" "${tmp}/pathgh/gh"
fixture9
out=$(run9 PATH="${tmp}/pathgh:${tools}")
[ $? -eq 0 ] && [ ! -e "${home9}/worktrees/branch" ] || fail "9: gh on PATH was not used: $out"
# The found gh is really asked: an open pull request on the branch still keeps the folder.
cp "${bin}/gh" "${tmp}/brew/gh"
cp "${bin}/prs" "${tmp}/prs.saved" 2>/dev/null || : >"${tmp}/prs.saved"
printf 'main\n' >"${bin}/prs"
fixture9
out=$(run9)
[ $? -eq 0 ] && [ -d "${home9}/worktrees/branch" ] || fail "9: an open pull request did not keep the folder: $out"
mv "${tmp}/prs.saved" "${bin}/prs"

# 10. A linked worktree whose folder is old but whose index, HEAD or HEAD reflog (kept in its
#     repository, outside the folder) changed within the window is still in use: kept. The same
#     folder with all three old is removed, so the recent file alone is what keeps it.
home10="${tmp}/home10"
repo10="${tmp}/repo10"
git clone -q "$remote" "$repo10" || exit 2
git -C "$repo10" remote set-url origin https://github.com/devantler-tech/fixture.git
run10() {
  CODEX_WORKTREE_RETENTION_HOME="$home10" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
    CODEX_WORKTREE_RETENTION_GH="${bin}/gh" bash "$impl" "$@" 2>&1
}
for f in index HEAD logs/HEAD; do
  rm -rf "$home10" && mkdir -p "${home10}/worktrees/task" || exit 2
  git -C "$repo10" worktree prune
  git -C "$repo10" worktree add -q --detach "${home10}/worktrees/task/repo" main || exit 2
  admin=$(git -C "${home10}/worktrees/task/repo" rev-parse --absolute-git-dir) || exit 2
  case "$admin" in "${home10}"/*) fail "10: the fixture's admin folder is inside the task folder" ;; esac
  age "${home10}/worktrees/task" && age "$admin"
  [ -e "${admin}/${f}" ] || fail "10: the fixture has no ${f}"
  touch "${admin}/${f}"
  out=$(run10 apply)
  rc=$?
  if [ "$rc" -ne 0 ] || [ ! -d "${home10}/worktrees/task" ] ||
    ! grep -qF "kept ${home10}/worktrees/task: recent git activity" <<<"$out"; then
    fail "10: a recent ${f} outside the folder did not keep it: $out"
  fi
done
age "$admin"
out=$(run10 apply)
rc=$?
if [ "$rc" -ne 0 ] || [ -e "${home10}/worktrees/task" ]; then
  fail "10: the same folder with old git state was not removed: $out"
fi
[ "$failures" -eq 0 ] && ok '10: a recent index, HEAD or reflog outside the folder keeps it'

# 11. The window can be whole hours: a folder untouched for two days goes at 24h and stays at 3
#     days. A bare number is still days.
home11="${tmp}/home11"
mkdir -p "${home11}/worktrees/task/sub" && printf 'x\n' >"${home11}/worktrees/task/sub/file" || exit 2
two_days=$(date -v-50H +%Y%m%d%H%M 2>/dev/null || date -d '50 hours ago' +%Y%m%d%H%M)
find "${home11}/worktrees/task" -exec touch -h -t "$two_days" {} +
run11() {
  CODEX_WORKTREE_RETENTION_HOME="$home11" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
    CODEX_WORKTREE_RETENTION_GH="${bin}/gh" bash "$impl" "$@" 2>&1
}
out=$(run11 dry-run 3)
rc=$?
if [ "$rc" -ne 0 ] || ! grep -qF "summary: age>3d " <<<"$out" || ! grep -qF "young=1 " <<<"$out"; then
  fail "11: a 3-day window did not keep a 2-day-old folder: $out"
fi
out=$(run11 dry-run 72h)
grep -qF 'young=1 ' <<<"$out" || fail "11: a 72h window did not keep a 2-day-old folder: $out"
out=$(run11 apply 24h)
rc=$?
if [ "$rc" -ne 0 ] || ! grep -qF "summary: age>24h " <<<"$out" || [ -e "${home11}/worktrees/task" ]; then
  fail "11: a 24h window did not remove a 2-day-old folder: $out"
fi
[ "$failures" -eq 0 ] && ok '11: the window can be given in hours, down to 24'

# 12. The archive (monorepo#2831): a folder kept only because it holds work, or because git cannot
#     read it, is archived, verified and removed once 3 days idle; every keep rule still holds.
home12="${tmp}/home12"
root12="${home12}/worktrees"
arch12="${tmp}/archive12"
repo12="${tmp}/repo12"
other12="${tmp}/other12"
mkdir -p "$root12" "$arch12" || exit 2
git clone -q "$remote" "$repo12" && git -C "$repo12" remote set-url origin https://github.com/devantler-tech/fixture.git || exit 2
git clone -q "$remote" "$other12" || exit 2
run12() {
  CODEX_WORKTREE_RETENTION_HOME="$home12" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
    CODEX_WORKTREE_RETENTION_GH="${bin}/gh" CODEX_WORKTREE_RETENTION_ARCHIVE_DIR="$arch12" \
    CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME=1 "$@" 2>&1
}
dirty12="${root12}/dirty"         # uncommitted work in a clone: archived
linked12="${root12}/linked"       # a linked worktree with an unpushed commit: archived with its registration
gone12="${root12}/gone"           # a checkout whose repository is gone, so git cannot read it: archived
young12="${root12}/young"         # uncommitted work, idle 2 days: kept until 3
pr12="${root12}/pr"               # uncommitted work on an open pull request's branch: kept
foreign12="${root12}/foreign-git" # a checkout of a repository that is not a worktree registration: kept
detached12="${root12}/detached"   # a detached linked worktree with an unpushed commit and a staged file: archived
corrupt12="${root12}/corrupt"     # git cannot read its index, and its branch heads an open pull request: kept
clone_into "$dirty12" && printf 'work\n' >"$dirty12/repo/new-file" || exit 2
mkdir -p "$linked12" && git -C "$repo12" worktree add -q -b codex/linked12 "$linked12/repo" main &&
  git -C "$linked12/repo" commit -q --allow-empty -m unpushed || exit 2
admin12=$(git -C "$linked12/repo" rev-parse --absolute-git-dir) || exit 2
mkdir -p "$detached12" && git -C "$repo12" worktree add -q --detach "$detached12/repo" main &&
  git -C "$detached12/repo" commit -q --allow-empty -m 'detached unpushed' &&
  printf 'staged\n' >"$detached12/repo/staged-file" && git -C "$detached12/repo" add staged-file || exit 2
dadmin12=$(git -C "$detached12/repo" rev-parse --absolute-git-dir) || exit 2
dhead12=$(git -C "$detached12/repo" rev-parse HEAD) || exit 2
clone_into "$corrupt12" && git -C "$corrupt12/repo" switch -q -c codex/feature-12b &&
  printf 'work\n' >"$corrupt12/repo/new-file" && printf 'not an index\n' >"$corrupt12/repo/.git/index" || exit 2
mkdir -p "$gone12/repo" && printf 'gitdir: %s\n' "${tmp}/removed-repo/.git/worktrees/gone" >"$gone12/repo/.git" &&
  printf 'work\n' >"$gone12/repo/file" || exit 2
clone_into "$young12" && printf 'work\n' >"$young12/repo/new-file" || exit 2
clone_into "$pr12" && git -C "$pr12/repo" switch -q -c codex/feature-12 && printf 'work\n' >"$pr12/repo/new-file" || exit 2
git -C "$pr12/repo" update-ref refs/remotes/origin/codex/feature-12 HEAD || exit 2
printf 'codex/feature-1\ncodex/feature-12\ncodex/feature-12b\n' >"${bin}/prs"
mkdir -p "$foreign12/repo" && printf 'gitdir: %s\n' "${other12}/.git" >"$foreign12/repo/.git" || exit 2
# Local clones share their object files (hard links), so the 2-day stamp goes first and the 30-day
# one then wins on every shared file; the young clone keeps its own files at 2 days.
find "$young12" -exec touch -h -t "$two_days" {} +
for d in "$dirty12" "$linked12" "$gone12" "$pr12" "$foreign12" "$detached12" "$corrupt12"; do age "$d"; done
age "$admin12" && age "$dadmin12" && age "${other12}/.git"

# Without the archive folder those folders are kept, as before.
out=$(CODEX_WORKTREE_RETENTION_HOME="$home12" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" bash "$impl" apply 24h 2>&1)
for d in "$dirty12" "$linked12" "$gone12"; do [ -d "$d" ] || fail "12: ${d} went without an archive: $out"; done
grep -qF "kept ${dirty12}: uncommitted changes" <<<"$out" || fail "12: without an archive the dirty clone was not kept: $out"

# A dry run names what it would archive and writes nothing.
out=$(run12 bash "$impl" dry-run 24h)
rc=$?
[ "$rc" -eq 0 ] || fail "12: a dry run with an archive exited ${rc}: $out"
grep -qF 'would archive=4 ' <<<"$out" || fail "12: the dry run did not count four folders to archive: $out"
[ -z "$(ls -A "$arch12")" ] || fail '12: a dry run wrote to the archive folder'

# A missing archive folder, or one on the worktrees' volume, archives nothing and is UNKNOWN.
out=$(CODEX_WORKTREE_RETENTION_HOME="$home12" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" CODEX_WORKTREE_RETENTION_ARCHIVE_DIR="${tmp}/not-mounted" \
  CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME=1 bash "$impl" apply 24h 2>&1)
[ $? -eq 2 ] && [ -d "$dirty12" ] && [ ! -e "${tmp}/not-mounted" ] ||
  fail "12: a missing archive folder was not refused, or was created: $out"
out=$(CODEX_WORKTREE_RETENTION_HOME="$home12" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" CODEX_WORKTREE_RETENTION_ARCHIVE_DIR="$arch12" bash "$impl" apply 24h 2>&1)
rc=$?
if [ "$rc" -ne 2 ] || [ ! -d "$dirty12" ] || ! grep -qF 'on the same volume as the worktrees' <<<"$out"; then
  fail "12: an archive folder on the worktrees' volume was not refused: $out"
fi

# An archive that cannot be read back keeps the folder and leaves no archive behind.
# A zstd that writes, and reads back, something that is not an archive. Its integrity test reads
# standard input, as no real one does, so a call that leaves the folder list there loses it; it
# passes, or fails when $bin/zstd-t-fail exists.
cat >"${bin}/bad-zstd" <<'EOF'
#!/bin/sh
out='' dec=0 last=''
for a in "$@"; do last=$a; done
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2 ;; -d*) dec=1 ;; -t*) cat >/dev/null; [ ! -e "${0%/*}/zstd-t-fail" ]; exit ;; esac
  shift
done
if [ "$dec" = 1 ]; then cat -- "$last"; exit 0; fi
cat >/dev/null
printf 'not an archive\n' >"$out"
EOF
chmod +x "${bin}/bad-zstd"
out=$(run12 env CODEX_WORKTREE_RETENTION_ZSTD="${bin}/bad-zstd" bash "$impl" apply 24h)
rc=$?
if [ "$rc" -ne 2 ] || [ ! -d "$dirty12" ] ||
  ! grep -qF "${dirty12} holds work (uncommitted changes) and was not archived: the archive could not be read back" <<<"$out"; then
  fail "12: an unreadable archive did not keep the folder as UNKNOWN: $out"
fi
[ -z "$(find "$arch12" -name '*.tar.zst' -print)" ] || fail '12: an unverified archive was left behind'
: >"${bin}/zstd-t-fail" || exit 2
out=$(run12 env CODEX_WORKTREE_RETENTION_ZSTD="${bin}/bad-zstd" bash "$impl" apply 24h)
rc=$?
rm -f "${bin}/zstd-t-fail"
if [ "$rc" -ne 2 ] || [ ! -d "$dirty12" ] ||
  ! grep -qF "${dirty12} holds work (uncommitted changes) and was not archived: the archive failed its integrity test" <<<"$out"; then
  fail "12: an archive that failed its integrity test did not keep the folder as UNKNOWN: $out"
fi
grep -qF 'examined=8 ' <<<"$out" || fail "12: a failed archive check stopped the run: $out"
[ -z "$(find "$arch12" -name '*.tar.zst' -print)" ] || fail '12: an archive that failed its integrity test was left behind'

# An archive another run already published under a folder's name is neither replaced nor removed.
day12="${arch12}/$(date -u +%Y-%m-%d)"
mkdir -p "$day12" && printf 'another run\n' >"${day12}/dirty.tar.zst" || exit 2

# Apply archives exactly those four, keeps the rest, and records each archive.
out=$(run12 bash "$impl" apply 24h)
rc=$?
[ "$rc" -eq 0 ] || fail "12: an apply with an archive exited ${rc}: $out"
for d in "$dirty12" "$linked12" "$gone12" "$detached12"; do
  [ -e "$d" ] && fail "12: ${d} was not archived and removed: $out"
done
grep -qF 'archived=4 ' <<<"$out" || fail "12: apply did not count four archives: $out"
grep -qF "kept ${corrupt12}: open pull request on codex/feature-12b" <<<"$out" ||
  fail "12: a checkout git cannot read, on an open pull request's branch, was not kept: $out"
[ "$(cat "${day12}/dirty.tar.zst")" = 'another run' ] || fail "12: another run's archive was replaced"
[ -n "$(find "$day12" -name 'dirty.*.tar.zst' -print)" ] || fail '12: the dirty clone was not archived under a new name'
[ -z "$(find "$day12" -name '.*' -print)" ] || fail "12: a temporary archive file was left behind: $(ls -A "$day12")"
rm -f "${day12}/dirty.tar.zst"
grep -qF "kept ${young12}: uncommitted changes (not archived: written within 3d)" <<<"$out" ||
  fail "12: a 2-day-idle folder with work was not kept: $out"
grep -qF "kept ${pr12}: open pull request on codex/feature-12" <<<"$out" ||
  fail "12: uncommitted work on an open pull request's branch was not kept: $out"
grep -qF "kept ${foreign12}: uncommitted changes (not archived: a checkout whose repository" <<<"$out" ||
  fail "12: a checkout of a repository outside the folder was not kept: $out"
day12=$(find "$arch12" -mindepth 1 -maxdepth 1 -type d -print)
[ -f "${day12}/RESTORE.md" ] || fail "12: the day's archive folder has no restore note"
[ "$(grep -c 'REMOVED:entries=' "${day12}/manifest.tsv")" -eq 4 ] || fail '12: the manifest does not hold four removals'
# The registration folder outside the task folder went into the archive, and the repository no
# longer lists the removed worktree.
grep -qF "${linked12};${admin12}" "${day12}/manifest.tsv" || fail '12: the linked worktree was archived without its registration'
grep -qF "$linked12" <<<"$(git -C "$repo12" worktree list --porcelain)" && fail '12: the archived worktree is still registered'
git -C "$repo12" rev-parse -q --verify refs/heads/codex/linked12 >/dev/null || fail '12: the branch of the archived worktree is gone'
# Each archive restores the work it held.
restore12="${tmp}/restore12"
mkdir -p "$restore12"
for f in "${day12}"/*.tar.zst; do zstd -dcq "$f" | tar -C "$restore12" -xf - || fail "12: ${f} does not extract"; done
[ -f "${restore12}${dirty12}/repo/new-file" ] && [ -f "${restore12}${gone12}/repo/file" ] &&
  [ -f "${restore12}${admin12}/HEAD" ] || fail '12: an archive does not hold the work it should'
# What a linked worktree held that no remote has is kept in its repository by a ref the manifest
# names, and survives the repository's garbage collection once the registration is pruned: its
# unpushed commit and its staged file.
dref12="refs/codex-archive/${day12##*/}/detached/${dadmin12##*/}"
lref12="refs/codex-archive/${day12##*/}/linked/${admin12##*/}"
if ! grep -qF "$dref12" "${day12}/manifest.tsv" || ! grep -qF "$lref12" "${day12}/manifest.tsv"; then
  fail "12: the manifest does not name the refs that keep the linked worktrees' commits"
fi
if ! git -C "$repo12" reflog expire --expire-unreachable=now --all || ! git -C "$repo12" gc -q --prune=now; then
  fail '12: gc failed'
fi
git -C "$repo12" merge-base --is-ancestor "$dhead12" "$dref12" 2>/dev/null ||
  fail "12: the detached worktree's unpushed commit did not survive garbage collection"
[ "$(git -C "$repo12" show "${dref12}:staged-file" 2>/dev/null)" = staged ] ||
  fail "12: the detached worktree's staged file did not survive garbage collection"
git -C "$repo12" rev-parse -q --verify "$lref12" >/dev/null || fail "12: no ref keeps the linked worktree's unpushed commit"
[ -z "$(git -C "$repo12" for-each-ref 'refs/codex-archive/*/dirty' 'refs/codex-archive/*/gone')" ] ||
  fail '12: refs were made for folders without a linked worktree'
# The archive holds them too, as a bundle that restores into a fresh clone of the remote, without
# the repository the worktree belonged to.
fresh12="${tmp}/fresh12"
git clone -q "$remote" "$fresh12" || exit 2
dbundle12=''
while IFS= read -r b; do
  if grep -qF " ${dref12}" <<<"$(git bundle list-heads "$b" 2>/dev/null)"; then dbundle12=$b; fi
done < <(find "$restore12" -path '*/codex-archive-bundles/*.bundle' -print)
if [ -z "$dbundle12" ]; then
  fail "12: the archive holds no bundle of the detached worktree's commits"
elif ! git -C "$fresh12" fetch -q "$dbundle12" "${dref12}:refs/restored" 2>/dev/null; then
  fail '12: the bundle does not restore into a fresh clone of the remote'
else
  git -C "$fresh12" merge-base --is-ancestor "$dhead12" refs/restored 2>/dev/null ||
    fail "12: the restored bundle lacks the detached worktree's unpushed commit"
  [ "$(git -C "$fresh12" show refs/restored:staged-file 2>/dev/null)" = staged ] ||
    fail "12: the restored bundle lacks the detached worktree's staged file"
fi

# A manifest row that cannot be written leaves the run UNKNOWN; the log names the archive.
late12="${root12}/late"
clone_into "$late12" && printf 'work\n' >"$late12/repo/new-file" && age "$late12" || exit 2
chmod a-w "${day12}/manifest.tsv"
out=$(run12 bash "$impl" apply 24h)
rc=$?
chmod u+w "${day12}/manifest.tsv"
if [ "$rc" -ne 2 ] || ! grep -qF "UNKNOWN: the manifest of ${day12} has no row for ${late12} (archive ${day12}/late.tar.zst" <<<"$out" ||
  [ ! -f "${day12}/late.tar.zst" ]; then
  fail "12: an unwritten manifest row did not leave the run UNKNOWN with the archive named: $out"
fi
# A checkout git cannot read whose HEAD file names no full object is not taken for a detached one:
# its open pull-request rule cannot be settled, so it is kept and the run is UNKNOWN.
badhead12="${root12}/bad-head"
clone_into "$badhead12" && printf 'work\n' >"$badhead12/repo/new-file" && printf 'abc\n' >"$badhead12/repo/.git/HEAD" &&
  age "$badhead12" || exit 2
out=$(run12 bash "$impl" apply 24h)
rc=$?
if [ "$rc" -ne 2 ] || [ ! -d "$badhead12" ] || ! grep -qF "UNKNOWN: a checkout under ${badhead12} could not be judged; kept" <<<"$out"; then
  fail "12: a malformed HEAD was taken for a detached one: $out"
fi
rm -rf "$badhead12"
[ "$failures" -eq 0 ] && ok '12: folders holding work are archived, verified and removed after 3 idle days'

# 13. Two runs at once (the hook's run and a manual or backstop one can always overlap) lose
#     nothing: every folder that goes has an archive that holds its work, no temporary file is left,
#     and a later run finishes what both kept.
home13="${tmp}/home13"
root13="${home13}/worktrees"
arch13="${tmp}/archive13"
repo13="${tmp}/repo13"
mkdir -p "$root13" "$arch13" || exit 2
git clone -q "$remote" "$repo13" && git -C "$repo13" remote set-url origin https://github.com/devantler-tech/fixture.git || exit 2
run13() {
  CODEX_WORKTREE_RETENTION_HOME="$home13" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
    CODEX_WORKTREE_RETENTION_GH="${bin}/gh" CODEX_WORKTREE_RETENTION_ARCHIVE_DIR="$arch13" \
    CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME=1 bash "$impl" apply 24h 2>&1
}
for i in 1 2 3 4 5 6; do
  clone_into "${root13}/c${i}" && printf 'work %s\n' "$i" >"${root13}/c${i}/repo/work-${i}" || exit 2
done
for i in 1 2; do
  mkdir -p "${root13}/w${i}" && git -C "$repo13" worktree add -q --detach "${root13}/w${i}/repo" main &&
    printf 'work w%s\n' "$i" >"${root13}/w${i}/repo/work-w${i}" && git -C "${root13}/w${i}/repo" add "work-w${i}" || exit 2
done
age "$root13" && age "${repo13}/.git/worktrees"
run13 >"${tmp}/run13a" &
pa=$!
run13 >"${tmp}/run13b" &
pb=$!
wait "$pa"
wait "$pb"
run13 >"${tmp}/run13c"
rc=$?
[ "$rc" -eq 0 ] || fail "13: the run after two overlapping ones exited ${rc}: $(cat "${tmp}/run13c")"
[ -z "$(ls -A "$root13")" ] || fail "13: folders are left after the overlapping runs and one more: $(ls -A "$root13")"
day13=$(find "$arch13" -mindepth 1 -maxdepth 1 -type d -print)
[ -z "$(find "$arch13" -name '.*' -print)" ] || fail "13: a temporary archive file was left behind: $(find "$arch13" -name '.*')"
restore13="${tmp}/restore13"
for i in 1 2 3 4 5 6 w1 w2; do
  case "$i" in w*) task="$i" file="${root13}/${i}/repo/work-${i}" ;; *) task="c${i}" file="${root13}/c${i}/repo/work-${i}" ;; esac
  found=0
  for f in "${day13}/${task}".*tar.zst "${day13}/${task}.tar.zst"; do
    [ -f "$f" ] || continue
    rm -rf "$restore13" && mkdir -p "$restore13" && zstd -dcq "$f" | tar -C "$restore13" -xf - 2>/dev/null &&
      [ -f "${restore13}${file}" ] && found=1
  done
  [ "$found" -eq 1 ] || fail "13: no archive of ${task} holds its work"
done
[ "$failures" -eq 0 ] && ok '13: two runs at once lose nothing'

# 14. The day's manifest and restore note are made by another run after this run found them
#     missing and before it wrote them (a mktemp on PATH makes them at exactly that point): this
#     run keeps the other's rows and note, and adds its own row.
home14="${tmp}/home14"
root14="${home14}/worktrees"
arch14="${tmp}/archive14"
race14="${tmp}/race14"
mkdir -p "$root14" "$arch14" "$race14" || exit 2
cat >"${race14}/mktemp" <<EOF || exit 2
#!/bin/bash
case "\${1:-}" in
  */.manifest.tsv.XXXXXX) printf 'folder\tarchive\n/other/run\tother.tar.zst\n' >"\${1%/*}/manifest.tsv" ;;
  */.RESTORE.md.XXXXXX) printf 'the other run wrote this\n' >"\${1%/*}/RESTORE.md" ;;
esac
exec $(command -v mktemp) "\$@"
EOF
chmod +x "${race14}/mktemp" || exit 2
clone_into "${root14}/c1" && printf 'work\n' >"${root14}/c1/repo/work-1" || exit 2
age "$root14"
# shellcheck disable=SC2031 # only case 9 changes PATH, inside its own subshell; this is the test's own PATH
out=$(PATH="${race14}:${PATH}" CODEX_WORKTREE_RETENTION_HOME="$home14" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" CODEX_WORKTREE_RETENTION_ARCHIVE_DIR="$arch14" \
  CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME=1 bash "$impl" apply 24h 2>&1)
rc=$?
day14=$(find "$arch14" -mindepth 1 -maxdepth 1 -type d -print)
[ "$rc" -eq 0 ] || fail "14: the run exited ${rc}: ${out}"
grep -qxF "$(printf '/other/run\tother.tar.zst')" "${day14}/manifest.tsv" 2>/dev/null ||
  fail "14: the other run's manifest row was lost: $(cat "${day14}/manifest.tsv" 2>&1)"
grep -qF "$(printf '%s\t' "${root14}/c1")" "${day14}/manifest.tsv" 2>/dev/null ||
  fail "14: this run's manifest row is missing: $(cat "${day14}/manifest.tsv" 2>&1)"
[ "$(cat "${day14}/RESTORE.md" 2>/dev/null)" = 'the other run wrote this' ] ||
  fail "14: the other run's restore note was replaced"
[ -z "$(find "$day14" -name '.*' -print)" ] || fail "14: a temporary file was left behind: $(find "$day14" -name '.*')"
[ "$failures" -eq 0 ] && ok "14: a manifest another run makes at the same time is never replaced"

# 15. A submodule populated in a linked worktree keeps its repository inside that worktree's
#     registration folder (<repository>/.git/worktrees/<name>/modules/<sub>), and the prune at the
#     end of a run deletes that folder with all of it. So such a repository is judged as one that
#     dies with the task folder: no branch only it holds, no worktree of it elsewhere. Archived, it
#     goes into the archive whole. A control whose submodule holds nothing unpushed still goes.
home15="${tmp}/home15"
root15="${home15}/worktrees"
arch15="${tmp}/archive15"
subremote15="${tmp}/sub15.git"
superremote15="${tmp}/super15.git"
repo15="${tmp}/repo15"
mkdir -p "$root15" "$arch15" || exit 2
git init -q --bare -b main "$subremote15" && git init -q --bare -b main "$superremote15" || exit 2
git init -q -b main "${tmp}/subseed15" && git -C "${tmp}/subseed15" commit -q --allow-empty -m sub &&
  git -C "${tmp}/subseed15" push -q "$subremote15" main || exit 2
git init -q -b main "${tmp}/superseed15" &&
  git -C "${tmp}/superseed15" -c protocol.file.allow=always submodule add -q "$subremote15" sub &&
  git -C "${tmp}/superseed15" commit -q -m super && git -C "${tmp}/superseed15" push -q "$superremote15" main || exit 2
git clone -q "$superremote15" "$repo15" || exit 2
# wt15 <task> adds a detached linked worktree of repo15 at <task>/repo and populates its submodule.
wt15() {
  mkdir -p "$1" && git -C "$repo15" worktree add -q --detach "$1/repo" main &&
    git -C "$1/repo" -c protocol.file.allow=always submodule update -q --init
}
branch15="${root15}/branch"     # the submodule's repository holds a branch no remote has: kept, then archived
outside15="${root15}/outside"   # the submodule's repository has a worktree outside the folder: kept
clean15="${root15}/clean"       # the submodule's repository holds nothing unpushed: removed
unread15="${root15}/unreadable" # git cannot read the worktree; its submodule has a worktree outside: kept
outwt15="${tmp}/outside15-wt"
unreadwt15="${tmp}/unreadable15-wt"
wt15 "$branch15" && wt15 "$outside15" && wt15 "$clean15" && wt15 "$unread15" || exit 2
case "$(git -C "$branch15/repo/sub" rev-parse --path-format=absolute --git-common-dir)" in
  "${repo15}/.git/worktrees/"*/modules/sub) ;;
  *) fail '15: the fixture submodule does not keep its repository in the registration folder' ;;
esac
git -C "$branch15/repo/sub" switch -q -c local-work && git -C "$branch15/repo/sub" commit -q --allow-empty -m 'local only' &&
  git -C "$branch15/repo/sub" switch -q --detach HEAD~1 || exit 2
git -C "$outside15/repo/sub" worktree add -q --detach "$outwt15" HEAD &&
  git -C "$unread15/repo/sub" worktree add -q --detach "$unreadwt15" HEAD || exit 2
age "$root15" && age "${repo15}/.git/worktrees"
out=$(CODEX_WORKTREE_RETENTION_HOME="$home15" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" bash "$impl" apply 24h 2>&1)
rc=$?
[ "$rc" -eq 0 ] || fail "15: the run without an archive exited ${rc}: ${out}"
grep -qF "kept ${branch15}: unpushed commits" <<<"$out" ||
  fail "15: a branch only the submodule's repository holds did not keep the folder: ${out}"
grep -qF "kept ${outside15}: repository of a worktree outside the folder" <<<"$out" ||
  fail "15: a worktree of the submodule's repository outside the folder did not keep it: ${out}"
[ ! -e "$clean15" ] || fail "15: a folder whose submodule holds nothing unpushed was kept: ${out}"
git -C "$branch15/repo/sub" rev-parse -q --verify refs/heads/local-work >/dev/null 2>&1 ||
  fail "15: the submodule's local branch is gone"
# Now git cannot read the last worktree, so only the archive may take it, and only the archive's
# own check can see the submodule's worktree outside.
printf 'not an index\n' >"$(git -C "$unread15/repo" rev-parse --absolute-git-dir)/index" || exit 2
age "$unread15" && age "${repo15}/.git/worktrees"
out=$(CODEX_WORKTREE_RETENTION_HOME="$home15" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" CODEX_WORKTREE_RETENTION_ARCHIVE_DIR="$arch15" \
  CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME=1 bash "$impl" apply 24h 2>&1)
rc=$?
[ "$rc" -eq 0 ] || fail "15: the run with an archive exited ${rc}: ${out}"
grep -qF "archived ${branch15} (unpushed commits" <<<"$out" ||
  fail "15: the folder whose submodule holds a local branch was not archived: ${out}"
found15=0
for f in "$arch15"/*/branch*.tar.zst; do
  [ -f "$f" ] || continue
  grep -q 'modules/sub/refs/heads/local-work$' <<<"$(zstd -dcq "$f" | tar -tf - 2>/dev/null)" && found15=1
done
[ "$found15" -eq 1 ] || fail "15: the archive does not hold the submodule's local branch"
grep -qF "kept ${outside15}: repository of a worktree outside the folder" <<<"$out" ||
  fail "15: with an archive, a worktree of the submodule's repository outside the folder did not keep it: ${out}"
grep -qF "kept ${unread15}: git cannot read a checkout in it (not archived: repository of a worktree outside the folder)" <<<"$out" ||
  fail "15: the archive took a folder whose submodule's repository has a worktree outside it: ${out}"
for w in "$outwt15" "$unreadwt15"; do
  git -C "$w" rev-parse -q --verify HEAD >/dev/null 2>&1 || fail "15: the submodule's worktree ${w} outside the folder is broken"
done
[ "$failures" -eq 0 ] && ok '15: a repository in a pruned registration folder is judged as one that goes with the folder'

# 16. A scratch `git init` with files staged and nothing committed yet has an unborn HEAD and no
#     remote. Codex leaves such checkouts (3 on 2026-12-17). HEAD names no commit, so it holds
#     nothing the branches do not: the folder is judged by its staged work, kept without an
#     archive and archived with one. Before, `rev-list HEAD` failed and the folder stayed UNKNOWN
#     on every run, never archived, and every run exited 2.
home16="${tmp}/home16"
root16="${home16}/worktrees"
arch16="${tmp}/archive16"
unborn16="${root16}/unborn"
mkdir -p "${unborn16}" "$arch16" || exit 2
git init -q -b main "${unborn16}/source" && printf 'staged\n' >"${unborn16}/source/work" &&
  git -C "${unborn16}/source" add work || exit 2
age "$root16"
run16() {
  CODEX_WORKTREE_RETENTION_HOME="$home16" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
    CODEX_WORKTREE_RETENTION_GH="${bin}/gh" "$@" bash "$impl" apply 24h 2>&1
}
out=$(run16 env)
rc=$?
[ "$rc" -eq 0 ] || fail "16: the run without an archive exited ${rc}: ${out}"
grep -qF "kept ${unborn16}: uncommitted changes" <<<"$out" ||
  fail "16: staged work in a checkout with no commit did not keep the folder: ${out}"
out=$(run16 env CODEX_WORKTREE_RETENTION_ARCHIVE_DIR="$arch16" CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME=1)
rc=$?
[ "$rc" -eq 0 ] || fail "16: the run with an archive exited ${rc}: ${out}"
grep -qF "archived ${unborn16} (uncommitted changes" <<<"$out" ||
  fail "16: a checkout with no commit was not archived: ${out}"
[ ! -e "$unborn16" ] || fail "16: the archived folder is still there: ${out}"
[ "$failures" -eq 0 ] && ok '16: a checkout with nothing committed yet is judged by its staged work'

# 17. A writer that comes back between the last check and the removal never loses its write
#     (CodeRabbit on #5499). The folder is renamed aside before it is checked for the last time,
#     so a write by its path after that lands in a new folder of that name, which stays; a write
#     into the renamed folder, or a process holding it open, is seen by the last check, and the
#     folder goes back to its name.
#     The test hook writes at those moments, on both the plain and the archive path.
home17="${tmp}/home17"
root17="${home17}/worktrees"
arch17="${tmp}/archive17"
late17="${root17}/late"       # clean: removed, then written by its path
latearc17="${root17}/latearc" # holds work: archived and removed, then written by its path
back17="${root17}/back"       # clean: written into while renamed aside: kept under its name
busy17="${root17}/busy"       # clean: opened by a process while renamed aside: kept under its name
mkdir -p "$arch17" || exit 2
clone_into "$late17" && clone_into "$latearc17" && clone_into "$back17" && clone_into "$busy17" || exit 2
printf 'work\n' >"${latearc17}/repo/work" || exit 2
cat >"${bin}/hook17" <<'EOF'
#!/bin/sh
case "$1:$2:${3:-}" in
  removing:*/late:* | removing:*/latearc:*) mkdir -p "$2" && printf 'late\n' >"$2/late-work" ;;
  renamed:*:*/back) printf 'late\n' >"$2/late-work" ;;
  renamed:*:*/busy) printf '%s\n' "$2" >>"$HOOK17_OPEN" ;;
esac
exit 0
EOF
chmod +x "${bin}/hook17" || exit 2
age "$root17"
cp "${bin}/open" "${tmp}/open17.saved" || exit 2
out=$(CODEX_WORKTREE_RETENTION_HOME="$home17" CODEX_WORKTREE_RETENTION_LSOF="${bin}/lsof" \
  CODEX_WORKTREE_RETENTION_GH="${bin}/gh" CODEX_WORKTREE_RETENTION_ARCHIVE_DIR="$arch17" \
  CODEX_WORKTREE_RETENTION_ARCHIVE_SAME_VOLUME=1 CODEX_WORKTREE_RETENTION_TEST_HOOK="${bin}/hook17" \
  HOOK17_OPEN="${bin}/open" bash "$impl" apply 24h 2>&1)
rc=$?
mv "${tmp}/open17.saved" "${bin}/open" || exit 2
[ "$rc" -eq 0 ] || fail "17: the run exited ${rc}: ${out}"
for w in "$late17" "$latearc17" "$back17"; do
  [ -f "${w}/late-work" ] || fail "17: a write into ${w} after its last check was lost: ${out}"
done
[ ! -e "${late17}/repo" ] || fail "17: the judged folder ${late17} was not removed: ${out}"
grep -qF "archived ${latearc17} (uncommitted changes" <<<"$out" || fail "17: the folder holding work was not archived: ${out}"
grep -qF "kept ${back17}: changed as it was removed" <<<"$out" ||
  fail "17: a folder written into after it was renamed aside was not kept: ${out}"
[ -d "${back17}/repo/.git" ] || fail "17: the kept folder ${back17} did not go back to its name whole"
grep -qF "kept ${busy17}: changed as it was removed" <<<"$out" ||
  fail "17: a folder a process opened after it was renamed aside was not kept: ${out}"
[ -d "${busy17}/repo/.git" ] || fail "17: the kept folder ${busy17} did not go back to its name whole"
[ -z "$(find "$root17" -mindepth 1 -maxdepth 1 -name '.retiring.*' -print)" ] ||
  fail "17: a folder was left renamed aside: $(ls -A "$root17")"
[ "$failures" -eq 0 ] && ok '17: a write after the last check is never removed'

tests_finished=1
if [ "$failures" -gt 0 ]; then
  printf '%d failure(s)\n' "$failures" >&2
  exit 1
fi
echo 'all codex-worktree-retention tests passed'
