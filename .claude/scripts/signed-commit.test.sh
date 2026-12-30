#!/usr/bin/env bash
# Test for signed-commit.sh (monorepo#5621). A stub gh records every call and its request, so a
# refusal can be shown to have reached GitHub not at all.
# shellcheck disable=SC2016 # The dollar names in single quotes are jq's own.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/signed-commit.sh"
tmp="$(mktemp -d)"
finished=0
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
  local rc=$?
  rm -rf "$tmp"
  if [ "$finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "signed-commit.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    rc=1
  fi
  exit "$rc"
}
trap cleanup EXIT

fails=0
asserts=0
check() { # <label> <0 when it holds>
  asserts=$((asserts + 1))
  if [ "$2" = 0 ]; then echo "ok   $1"; else
    echo "FAIL $1 (rc=$rc out=$out err=$err)"
    fails=$((fails + 1))
  fi
}

HEAD=1111111111111111111111111111111111111111
FIRST=2222222222222222222222222222222222222222
SECOND=3333333333333333333333333333333333333333
mkdir "$tmp/bin"
# Each call appends one line to $LOG, and a body sent with --input is kept as $LOG.<call number>.
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" | tr '\n' ' ' >>"$LOG"
echo >>"$LOG"
n=$(($(wc -l <"$LOG")))
prev=''
for arg in "$@"; do
  if [ "$prev" = --input ]; then cp "$arg" "$LOG.$n"; fi
  prev=$arg
done
case "$*" in
"api graphql --input"*)
  [ "${COMMIT_FAILS:-0}" = 0 ] || exit 1
  echo "2222222222222222222222222222222222222222 ${SIGNED:-true}" ;;
"api graphql -f owner="*) echo "${MODE:-33188} 4444444444444444444444444444444444444444" ;;
"api repos/o/r/git/refs "*) [ "${CREATE_FAILS:-0}" = 0 ] ;;
"api repos/o/r/git/trees "*) echo 5555555555555555555555555555555555555555 ;;
"api repos/o/r/git/commits "*) echo "3333333333333333333333333333333333333333 ${SIGNED2:-true}" ;;
"api --method PATCH repos/o/r/git/refs/heads/kagent/x "*) ;;
*) echo "stub: unexpected call: $*" >&2; exit 64 ;;
esac
STUB
chmod +x "$tmp/bin/gh"

case_dir() { # starts a case with a fresh folder and call log
  work="$tmp/$1"
  mkdir -p "$work/tree/sub"
  LOG="$work/log"
  : >"$LOG"
  export LOG
  printf 'one\n' >"$work/tree/a.txt"
  printf 'two words\n' >"$work/tree/sub/b c.txt"
}
commit() { # <arguments...> — runs the script with a complete, valid start
  rc=0
  out=$(PATH="$tmp/bin:$PATH" bash "$script" --repo o/r --branch kagent/x --expected-head "$HEAD" \
    --dir "$work/tree" --headline 'fix: one' "$@" 2>"$work/err") || rc=$?
  err=$(cat "$work/err")
}
calls() { wc -l <"$LOG" | tr -d ' '; }
refused() { # <label> <stderr fragment> — exit 2, nothing printed and no call to GitHub
  local held=1
  if [ "$rc" = 2 ] && [ -z "$out" ] && [ "$(calls)" = 0 ] && grep -qF -- "$2" <<<"$err"; then held=0; fi
  check "$1" "$held"
}
holds() { # <label> <command...>
  local label=$1 held=1
  shift
  if "$@" >/dev/null 2>&1; then held=0; fi
  check "$label" "$held"
}

# ── what must never reach GitHub ──────────────────────────────────────────────
case_dir missing-file
commit a.txt gone.txt
refused "a missing file stops the script and is never read as a deletion" "the file is not there: 'gone.txt'"

case_dir missing-folder
rm "$work/tree/a.txt" "$work/tree/sub/b c.txt"
rmdir "$work/tree/sub" "$work/tree"
commit a.txt
refused "a missing folder stops the script" "the folder is not there"
commit --delete a.txt
refused "a missing folder also stops a named deletion" "the folder is not there"

case_dir still-there
commit --delete a.txt
refused "a deletion of a file that is still there is refused" "still there: 'a.txt'"

case_dir paths
for path in ../a.txt /etc/hosts sub/../a.txt ./a.txt sub/ .git/config ''; do
  commit -- "$path"
  refused "the path '$path' is refused" "not a plain path"
done
commit $'a.txt\nsub/b c.txt'
refused "a path with a line break is refused" "line break"
commit a.txt a.txt
refused "a path named twice is refused" "named twice"
commit a.txt --delete b
refused "an option after a path is read as a path, not as a request" "not there"
ln -s a.txt "$work/tree/link"
commit link
refused "a link is refused" "a link cannot"
mkdir "$work/outside"
printf 'private\n' >"$work/outside/secret.txt"
ln -s "$work/outside" "$work/tree/sub/linked"
commit sub/linked/secret.txt
refused "a file behind a linked folder is refused, since it is outside the folder" "through a linked folder"
mkdir "$work/outside/deep"
printf 'private\n' >"$work/outside/deep/secret.txt"
commit a.txt sub/linked/deep/secret.txt
refused "a linked folder further up the path is refused too" "through a linked folder"
commit --delete sub/linked/gone.txt
refused "a deletion behind a linked folder is refused" "through a linked folder"
commit sub
refused "a folder is refused" "the file is not there: 'sub'"
commit
refused "a call that names nothing is refused" "at least one file"
commit --body-file "$work/nope" a.txt
refused "a missing body file is refused" "the body file"
commit --branch 'bad..name' a.txt
refused "an invalid branch name is refused" "not a branch name"
commit --expected-head main a.txt
refused "a head that is not a full sha is refused" "full commit sha"
commit --wrong a.txt
refused "an unknown option is refused" "unknown option"

# ── the commit ────────────────────────────────────────────────────────────────
case_dir plain
printf 'Why.\n\nCo-Authored-By: x\n' >"$work/body"
commit --body-file "$work/body" --delete old.txt a.txt 'sub/b c.txt'
check "a commit prints the new head and nothing else" "$([ "$rc" = 0 ] && [ "$out" = "$FIRST" ] && echo 0 || echo 1)"
check "files that are not executable need one call" "$([ "$(calls)" = 1 ] && echo 0 || echo 1)"
holds "the request holds the head, message, files and the named deletion" jq -e --arg head "$HEAD" '
  .variables.input as $i
  | $i.expectedHeadOid == $head
  and $i.branch == {repositoryNameWithOwner: "o/r", branchName: "kagent/x"}
  and $i.message == {headline: "fix: one", body: "Why.\n\nCo-Authored-By: x\n"}
  and ([$i.fileChanges.additions[] | {path, text: (.contents | @base64d)}]
       == [{path: "a.txt", text: "one\n"}, {path: "sub/b c.txt", text: "two words\n"}])
  and $i.fileChanges.deletions == [{path: "old.txt"}]' "$LOG.1"

case_dir no-deletion
commit a.txt
holds "a commit without --delete asks for no deletion" jq -e '.variables.input.fileChanges.deletions == []' "$LOG.1"

case_dir only-deletion
commit --delete old.txt
holds "a named deletion works on its own" jq -e '
  .variables.input.fileChanges == {additions: [], deletions: [{path: "old.txt"}]}' "$LOG.1"

case_dir create
commit --create a.txt
check "--create makes the branch at the expected head first" \
  "$([ "$rc" = 0 ] && grep -qF "git/refs -f ref=refs/heads/kagent/x -f sha=$HEAD" <(sed -n 1p "$LOG") && echo 0 || echo 1)"

case_dir create-fails
CREATE_FAILS=1 commit --create a.txt
check "a branch that cannot be made stops before the commit" "$([ "$rc" = 2 ] && [ -z "$out" ] && [ "$(calls)" = 1 ] && echo 0 || echo 1)"

case_dir refused-commit
COMMIT_FAILS=1 commit a.txt
check "a refused commit is exit 2 and prints no head" "$([ "$rc" = 2 ] && [ -z "$out" ] && echo 0 || echo 1)"

case_dir unsigned
SIGNED=false commit a.txt
check "a commit without a valid signature is exit 2" "$([ "$rc" = 2 ] && [ -z "$out" ] && echo 0 || echo 1)"

# ── the file mode ─────────────────────────────────────────────────────────────
case_dir mode
chmod +x "$work/tree/a.txt"
commit a.txt 'sub/b c.txt'
check "a new executable file gets a second commit, which is the printed head" \
  "$([ "$rc" = 0 ] && [ "$out" = "$SECOND" ] && [ "$(calls)" = 5 ] && echo 0 || echo 1)"
holds "the second commit changes only the executable file's mode" jq -e --arg base "$FIRST" '
  . == {base_tree: $base, tree: [{path: "a.txt", sha: "4444444444444444444444444444444444444444", mode: "100755", type: "blob"}]}' "$LOG.3"
holds "the second commit has the first as its only parent and names no author" jq -e --arg parent "$FIRST" '
  .parents == [$parent] and (keys == ["message", "parents", "tree"])' "$LOG.4"
check "the branch is moved without force" \
  "$(grep -qF -- "-f sha=$SECOND" <(sed -n 5p "$LOG") && ! grep -q force "$LOG" && echo 0 || echo 1)"

case_dir mode-kept
chmod +x "$work/tree/a.txt"
MODE=33261 commit a.txt
check "a file that is executable on the branch already needs no second commit" \
  "$([ "$rc" = 0 ] && [ "$out" = "$FIRST" ] && [ "$(calls)" = 2 ] && echo 0 || echo 1)"

case_dir mode-unsigned
chmod +x "$work/tree/a.txt"
SIGNED2=false commit a.txt
check "a second commit that GitHub did not sign never reaches the branch" \
  "$([ "$rc" = 2 ] && [ -z "$out" ] && ! grep -q PATCH "$LOG" && grep -qF 'not executable yet' <<<"$err" && echo 0 || echo 1)"

if [ "$fails" -gt 0 ]; then
  echo "signed-commit.test.sh: $fails of $asserts assertions failed" >&2
  exit 1
fi
echo "signed-commit.test.sh: all $asserts assertions passed"
finished=1
