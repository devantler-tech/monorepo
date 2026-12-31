#!/usr/bin/env bash
# test-inputs: .claude/**/*.json .claude/**/*.md .claude/**/*.sh .claude/guides/**
# test-inputs: .claude/scripts/contract-text.sh .github/workflows/ci.yaml .gitmodules AGENTS.md
# test-inputs: .claude/scripts/signed-commit.sh
# test-inputs: libraries/agent-plugins
# Self-test for bot-pr-adaptation-push.sh (monorepo#3885, #4654).
#
# The helper exists to make one ORDER impossible to skip: fence, confirm, then push. So every
# case asserts what reached the remote branch and which calls were made in which order, never
# only the exit status. `gh` is a stub driven by state files; git is real, against a bare
# fixture remote, behind a wrapper that only records each push in the same call log. The
# signed path runs signed-commit.sh with the same gh stub to capture the GraphQL mutation.
set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
impl="${script_dir}/bot-pr-adaptation-push.sh"

failures=0
fail() {
  printf 'bot-pr-adaptation-push test: FAIL — %s\n' "$*" >&2
  failures=$((failures + 1))
}

root=$(mktemp -d) || {
  printf 'cannot create fixture root\n' >&2
  exit 2
}
test_run_completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf -- "$root"
  if [ "${test_run_completed}" != 1 ]; then
    echo "bot-pr-adaptation-push.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
root=$(cd "$root" && pwd -P)
state="${root}/state"
bin="${root}/bin"
mkdir -p "$state" "$bin" || exit 2
real_git=$(command -v git) || exit 2
# The helper's own git calls must not meet a global hook, rewrite or signing setting.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# --- the stubs ------------------------------------------------------------------------------
cat >"${bin}/gh" <<'STUB'
#!/bin/sh
s=$GH_STUB_STATE
get() { cat "$s/$1"; }
case "$1 $2" in
  "api graphql")
    if [ "${3:-}" = --input ]; then
      printf 'signed-commit\n' >> "$s/calls"
      cp "$4" "$s/signed_request" || exit 1
      jq -e --arg head "$(get head)" '.variables.input.expectedHeadOid == $head' "$4" >/dev/null || exit 1
      signature=true
      case "$(get signed_mode)" in
        unavailable) exit 1 ;;
        unsigned) signature=false ;;
      esac
      [ "$(get signed_mode)" = nofollow ] || get signed_head > "$s/head"
      printf '%s %s\n' "$(get signed_head)" "$signature"
      exit
    fi
    printf 'queue\n' >> "$s/calls"
    case "$(get queue_mode)" in
      fail) exit 1 ;;
      missing) printf '{"data":{"repository":{"pullRequest":{"headRefOid":"%s"}}}}' "$(get head)"; exit ;;
      errors) printf '{"errors":[{"message":"unavailable"}],"data":{"repository":{"pullRequest":{"headRefOid":"%s","mergeQueueEntry":null}}}}' "$(get head)"; exit ;;
      moved) get queue_head > "$s/head" ;;
    esac
    if [ "$(get queued)" = 1 ]; then entry='{"id":"queue-entry"}'; else entry=null; fi
    printf '{"data":{"repository":{"pullRequest":{"headRefOid":"%s","mergeQueueEntry":%s}}}}' "$(get head)" "$entry"
    ;;
  "pr view")
    n=$(($(get reads) + 1)); printf '%s' "$n" > "$s/reads"
    printf 'view\n' >> "$s/calls"
    [ "$(get fail_read)" = "$n" ] && exit 1
    [ "$(get undraft_on_read)" = "$n" ] && printf 'false' > "$s/draft"
    if [ "$(get auto)" = armed ]; then auto='{"mergeMethod":"SQUASH"}'; else auto=null; fi
    if [ "$(get drop_auto)" = 1 ]; then autofield=''; else autofield="\"autoMergeRequest\":$auto,"; fi
    printf '{"state":"%s","isDraft":%s,%s"isCrossRepository":%s,"headRefOid":"%s","headRefName":"%s","author":{"is_bot":true,"login":"%s"}}\n' \
      "$(get prstate)" "$(get draft)" "$autofield" "$(get cross)" "$(get head)" "$(get branch)" "$(get author)"
    ;;
  "pr ready")
    printf 'ready-undo\n' >> "$s/calls"
    [ "$(get ready_mode)" = fail ] && exit 1
    [ "$(get ready_mode)" = noop ] || printf 'true' > "$s/draft"
    [ "$(get ready_clears_auto)" = 1 ] && printf 'none' > "$s/auto"
    [ -n "$(get move_head_to)" ] && get move_head_to > "$s/head"
    exit 0
    ;;
  "pr merge")
    printf 'disable-auto\n' >> "$s/calls"
    [ "$(get auto_mode)" = fail ] && exit 1
    [ "$(get auto_mode)" = noop ] || printf 'none' > "$s/auto"
    exit 0
    ;;
  *) printf 'unexpected:%s\n' "$*" >> "$s/calls"; exit 1 ;;
esac
STUB
cat >"${bin}/git" <<STUB
#!/bin/sh
# Records each push, and makes the pull request's head follow a push that succeeded, as GitHub
# does. git_mode: swallow = report success without pushing; nofollow = push, head stays behind.
s=\$GH_STUB_STATE
pushing=0; spec=''
for a in "\$@"; do
  [ "\$a" = push ] && pushing=1
  case "\$a" in *:refs/heads/*) spec=\$a ;; esac
done
[ "\$pushing" = 1 ] || exec "$real_git" "\$@"
printf 'push\n' >> "\$s/calls"
[ "\$(cat "\$s/queued")" = 1 ] && { printf 'GH006: queued branches cannot be updated\n' >&2; exit 1; }
[ "\$(cat "\$s/git_mode")" = swallow ] && exit 0
"$real_git" "\$@" || exit \$?
[ "\$(cat "\$s/git_mode")" = nofollow ] || printf '%s' "\${spec%%:*}" > "\$s/head"
exit 0
STUB
chmod +x "${bin}/gh" "${bin}/git"

# --- the repository fixture -----------------------------------------------------------------
# A bare remote with one bot branch at `base`; the work clone holds `fix`, one commit on top of
# it, and `stray`, a commit that does not descend from it.
g() { "$real_git" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
remote_repo="${root}/remote.git"
work="${root}/work"
branch=renovate/widget-2.x
g init -q --bare "$remote_repo" || fail 'fixture: init remote'
g init -q "$work" || fail 'fixture: init work'
# The remote is named by its GitHub URL, as a real checkout names it, and reaches the fixture
# through a rewrite in the clone's own config. `fork` is another repository with the same branch.
fork_repo="${root}/fork.git"
g init -q --bare "$fork_repo" || fail 'fixture: init fork'
g -C "$work" remote add origin https://github.com/acme/widgets.git
g -C "$work" remote add fork https://github.com/someone/widgets.git
g -C "$work" config "url.${remote_repo}.insteadOf" https://github.com/acme/widgets.git
g -C "$work" config "url.${fork_repo}.insteadOf" https://github.com/someone/widgets.git
g -C "$work" commit -q --allow-empty -m base || fail 'fixture: base commit'
base=$(g -C "$work" rev-parse HEAD)
g -C "$work" commit -q --allow-empty -m fix || fail 'fixture: fix commit'
fix=$(g -C "$work" rev-parse HEAD)
g -C "$work" checkout -q --orphan stray || fail 'fixture: stray branch'
g -C "$work" commit -q --allow-empty -m stray || fail 'fixture: stray commit'
stray=$(g -C "$work" rev-parse HEAD)
g -C "$work" checkout -q --detach "$base" || fail 'fixture: detach'
g -C "$work" commit -q --allow-empty -m other || fail 'fixture: other commit'
other=$(g -C "$work" rev-parse HEAD)

remote_head() { g -C "$remote_repo" rev-parse "refs/heads/${branch}" 2>/dev/null; }

# reset <draft> <auto> puts the pull request and the remote branch back to the start.
reset() {
  printf '%s' "$1" >"${state}/draft"
  printf '%s' "$2" >"${state}/auto"
  printf 'OPEN' >"${state}/prstate"
  printf 'false' >"${state}/cross"
  printf 'app/renovate' >"${state}/author"
  printf '%s' "$branch" >"${state}/branch"
  printf '%s' "$base" >"${state}/head"
  printf '%s' "$fix" >"${state}/signed_head"
  printf '0' >"${state}/reads"
  for f in fail_read undraft_on_read drop_auto ready_clears_auto ready_mode auto_mode move_head_to git_mode queue_mode queue_head queued signed_mode signed_request; do
    : >"${state}/${f}"
  done
  : >"${state}/calls"
  g -C "$work" push -q --force origin "${base}:refs/heads/${branch}" 2>/dev/null || fail 'fixture: reset remote'
  g -C "$work" push -q --force fork "${base}:refs/heads/${branch}" 2>/dev/null || fail 'fixture: reset fork'
}
set_state() { printf '%s' "$2" >"${state}/$1"; }
calls() { tr '\n' ' ' <"${state}/calls" | sed 's/ $//'; }

run() { # [<commit>] — sets out and rc
  out=$(GH_STUB_STATE="$state" PATH="${bin}:$PATH" \
    BOT_PR_ADAPTATION_PUSH_HEAD_WAIT_SECONDS="${HEAD_WAIT:-0}" "${TEST_BASH:-bash}" "$impl" --remote "${RUN_REMOTE:-origin}" \
    --repo acme/widgets --pr 7 --repo-dir "$work" --commit "${1:-$fix}" 2>&1)
  rc=$?
}

# expect_untouched <case>: nothing was pushed, and no push was even attempted.
expect_untouched() {
  [ "$(remote_head)" = "$base" ] || fail "$1: the remote branch moved to $(remote_head)"
  case " $(calls) " in *" push "*) fail "$1: a push was attempted ($(calls))" ;; esac
}

# --- 1. ready and armed: fenced, confirmed, then pushed — in that order ----------------------
reset false armed
run
[ "$rc" -eq 0 ] || fail "1: exit ${rc}, not 0: ${out}"
[ "$(calls)" = 'view ready-undo view disable-auto view queue push view' ] ||
  fail "1: the fence was not applied and confirmed before the push ($(calls))"
[ "$(remote_head)" = "$fix" ] || fail '1: the commit is not the remote branch head'
grep -qF "FENCED acme/widgets#7 draft=true auto_merge=none head=${base}" <<<"$out" ||
  fail '1: the confirmed fence was not reported'
grep -qF "PUSHED acme/widgets#7 ${fix} -> ${branch}" <<<"$out" || fail '1: the push was not reported'

# --- 1b. the draft conversion drops auto-merge by itself, as GitHub does: the disable that
#         would now be refused is never attempted, and the push still happens (monorepo#3904) --
reset false armed
set_state ready_clears_auto 1
set_state auto_mode fail
run
[ "$rc" -eq 0 ] || fail "1b: exit ${rc}, not 0: ${out}"
[ "$(calls)" = 'view ready-undo view view queue push view' ] ||
  fail "1b: a disable was attempted with nothing armed ($(calls))"
[ "$(remote_head)" = "$fix" ] || fail '1b: the commit is not the remote branch head'

# --- 2. already a draft with nothing armed: no change is made, both states are still read ----
reset true none
run
[ "$rc" -eq 0 ] || fail "2: exit ${rc}, not 0: ${out}"
[ "$(calls)" = 'view view queue push view' ] || fail "2: unexpected calls ($(calls))"
[ "$(remote_head)" = "$fix" ] || fail '2: the commit is not the remote branch head'

# --- 3. a draft with auto-merge armed: only the armed half is changed ------------------------
reset true armed
run
[ "$rc" -eq 0 ] || fail "3: exit ${rc}, not 0: ${out}"
[ "$(calls)" = 'view disable-auto view queue push view' ] || fail "3: unexpected calls ($(calls))"

# --- 4. a failed read is UNKNOWN, whichever read it is, and nothing is pushed ----------------
reset false armed
set_state fail_read 1
run
[ "$rc" -eq 2 ] || fail "4a: a failed first read exited ${rc}, not 2"
[ "$(calls)" = view ] || fail "4a: the pull request was changed after a failed read ($(calls))"
expect_untouched 4a
reset false armed
set_state fail_read 2
run
[ "$rc" -eq 2 ] || fail "4b: a failed read after the draft conversion exited ${rc}, not 2"
expect_untouched 4b
grep -q FENCED <<<"$out" && fail '4b: a fence nobody confirmed was reported as confirmed'
reset false armed
set_state fail_read 3
run
[ "$rc" -eq 2 ] || fail "4b2: a failed confirmation read exited ${rc}, not 2"
expect_untouched 4b2
grep -q FENCED <<<"$out" && fail '4b2: a fence nobody confirmed was reported as confirmed'
# A read without the auto-merge field cannot say "not armed".
reset true none
set_state drop_auto 1
run
[ "$rc" -eq 2 ] || fail "4c: a read with no auto-merge field exited ${rc}, not 2"
expect_untouched 4c

# --- 5. a fence step that fails, or reports success without effect, stops the push -----------
reset false armed
set_state ready_mode fail
run
[ "$rc" -eq 2 ] || fail "5a: a failed draft conversion exited ${rc}, not 2"
expect_untouched 5a
reset false armed
set_state auto_mode fail
run
[ "$rc" -eq 2 ] || fail "5b: a failed auto-merge disable exited ${rc}, not 2"
expect_untouched 5b
reset false armed
set_state ready_mode noop
run
[ "$rc" -eq 1 ] || fail "5c: a draft conversion with no effect exited ${rc}, not 1"
grep -qF 'still not a draft' <<<"$out" || fail '5c: the unconfirmed draft state was not named'
expect_untouched 5c
reset true armed
set_state auto_mode noop
run
[ "$rc" -eq 1 ] || fail "5d: an auto-merge disable with no effect exited ${rc}, not 1"
grep -qF 'still has auto-merge armed' <<<"$out" || fail '5d: the armed state was not named'
expect_untouched 5d

# --- 6. a head that moved is refused: by the confirmation read, and by the remote itself -----
reset false armed
set_state move_head_to "$other"
run
[ "$rc" -eq 1 ] || fail "6a: a head that moved between the reads exited ${rc}, not 1"
grep -qF "moved from ${base} to ${other}" <<<"$out" || fail '6a: the moved head was not named'
expect_untouched 6a
# The reads still say `base`, but the branch itself advanced: the unforced push is rejected.
reset true none
g -C "$work" push -q origin "${other}:refs/heads/${branch}" 2>/dev/null || fail 'fixture: advance remote'
run
[ "$rc" -eq 2 ] || fail "6b: a rejected push exited ${rc}, not 2"
[ "$(remote_head)" = "$other" ] || fail '6b: a branch that had moved was overwritten'
grep -q PUSHED <<<"$out" && fail '6b: a rejected push was reported as pushed'

# --- 7. not a pull request this helper is for: refused before anything is changed ------------
for pair in 'author devantler' 'author app/renovate-approve' 'prstate MERGED' 'cross true' \
  'branch -f' 'branch a..b'; do
  reset false armed
  set_state "${pair%% *}" "${pair#* }"
  run
  [ "$rc" -eq 1 ] || fail "7: ${pair} exited ${rc}, not 1: ${out}"
  [ "$(calls)" = view ] || fail "7: ${pair} still changed the pull request ($(calls))"
  expect_untouched "7 (${pair})"
done
reset false armed
run "$stray"
[ "$rc" -eq 1 ] || fail "7: a commit that does not descend from the head exited ${rc}, not 1"
[ "$(calls)" = view ] || fail "7: an unrelated commit still changed the pull request ($(calls))"
expect_untouched '7 (unrelated commit)'
reset false armed
run "$base"
[ "$rc" -eq 1 ] || fail "7: pushing the current head exited ${rc}, not 1"

# --- 8. a pull request that left draft after the push is not reported as done ---------------
reset false armed
set_state undraft_on_read 4
run
[ "$rc" -eq 2 ] || fail "8: a pull request no longer a draft after the push exited ${rc}, not 2"
grep -q PUSHED <<<"$out" && fail '8: a pull request no longer fenced was reported as done'

# --- 9. usage errors are UNKNOWN and reach nothing -------------------------------------------
reset false armed
run "${fix%????}"
[ "$rc" -eq 2 ] || fail "9: an abbreviated sha exited ${rc}, not 2"
[ -z "$(calls)" ] || fail "9: a usage error still called out ($(calls))"

# --- 10. the remote must be the pull request's repository -------------------------------------
# A second remote with the same branch accepts the push, so the remote's own read-back cannot
# tell: the helper has to refuse before it changes anything.
fork_head() { g -C "$fork_repo" rev-parse "refs/heads/${branch}" 2>/dev/null; }
for r in fork . nosuch; do
  reset false armed
  RUN_REMOTE=$r run
  [ "$rc" -eq 2 ] || fail "10: --remote ${r} exited ${rc}, not 2: ${out}"
  [ -z "$(calls)" ] || fail "10: --remote ${r} still reached the pull request or pushed ($(calls))"
  expect_untouched "10 (--remote ${r})"
  [ "$(fork_head)" = "$base" ] || fail "10: --remote ${r} pushed to the other repository"
done

# A second push URL would receive the commit unchecked, whichever order they are listed in.
reset false armed
g -C "$work" config --add remote.origin.pushurl https://github.com/someone/widgets.git
g -C "$work" config --add remote.origin.pushurl https://github.com/acme/widgets.git
run
g -C "$work" config --unset-all remote.origin.pushurl
[ "$rc" -eq 2 ] || fail "10: a remote with two push URLs exited ${rc}, not 2"
[ -z "$(calls)" ] || fail "10: a remote with two push URLs still reached the pull request ($(calls))"
[ "$(fork_head)" = "$base" ] || fail '10: the second push URL received the commit'

# --- 11. the pull request must show the commit as its head before PUSHED is said --------------
# 11a. a push that reports success without delivering is caught by the branch read-back.
reset true none
set_state git_mode swallow
run
[ "$rc" -eq 2 ] || fail "11a: a push that delivered nothing exited ${rc}, not 2"
grep -qF 'after the push' <<<"$out" || fail '11a: the branch read-back did not catch the undelivered push'
[ "$(calls)" = 'view view queue push' ] || fail "11a: the run went on after the failed read-back ($(calls))"
grep -q PUSHED <<<"$out" && fail '11a: an undelivered push was reported as pushed'
# 11b. the branch has the commit but the pull request never shows it.
reset true none
set_state git_mode nofollow
run
[ "$rc" -eq 2 ] || fail "11b: a pull request whose head never followed exited ${rc}, not 2"
grep -q PUSHED <<<"$out" && fail '11b: a commit the pull request does not show was reported as pushed'
# 11c. a head that trails the push is waited for, one read a second, up to the wait.
reset true none
set_state git_mode nofollow
HEAD_WAIT=1 run
[ "$(calls)" = 'view view queue push view view' ] ||
  fail "11c: the head was not read again within the wait ($(calls))"

# --- 12. an abort is UNKNOWN, never "refused" and never success ------------------------------
# With stdout closed the FENCED line cannot be written, so the run aborts before the push.
reset false armed
GH_STUB_STATE="$state" PATH="${bin}:$PATH" bash "$impl" --repo acme/widgets --pr 7 \
  --repo-dir "$work" --commit "$fix" >&- 2>/dev/null
rc=$?
[ "$rc" -eq 2 ] || fail "12: an aborted run exited ${rc}, not 2"
expect_untouched 12
# With stderr closed as well, the UNKNOWN message itself cannot be written.
reset false armed
GH_STUB_STATE="$state" PATH="${bin}:$PATH" bash "$impl" --repo not-a-repo --pr 7 \
  --repo-dir "$work" --commit "$fix" >&- 2>&-
rc=$?
[ "$rc" -eq 2 ] || fail "12: a usage error with stderr closed exited ${rc}, not 2"

# --- 13. a draft may retain a queue entry; never try a repair push into that entry -----------
reset true none
set_state queued 1
run
[ "$rc" = 1 ] || fail "13: queued draft exited $rc, not a precise refusal: $out"
grep -qF 'dequeue' <<<"$out" || fail '13: normal dequeue was not named'
expect_untouched 13
# A failed external dequeue leaves the same entry: retrying still refuses without a push.
run
[ "$rc" = 1 ] || fail '13b: retained queue entry was not refused again'
expect_untouched 13b
# After a verified external dequeue, the ordinary repair path works and stays draft.
set_state queued ''
run
[ "$rc" = 0 ] && [ "$(remote_head)" = "$fix" ] && [ "$(cat "$state/draft")" = true ] ||
  fail "13c: unqueued repair failed or left draft: $out"

for mode in fail missing errors; do
  reset true none
  set_state queue_mode "$mode"
  run
  [ "$rc" = 2 ] || fail "14 ($mode): unreadable queue exited $rc, not UNKNOWN"
  expect_untouched "14 ($mode)"
done
reset true none
set_state queue_mode moved
set_state queue_head "$other"
run
[ "$rc" = 1 ] || fail "15: head movement during queue read exited $rc, not refusal"
expect_untouched 15

# --- 16. a signed adaptation is fenced and uses the exact branch and expected head ---------
run_signed() { # <expected head> — sets out and rc
  out=$(GH_STUB_STATE="$state" PATH="${bin}:$PATH" \
    BOT_PR_ADAPTATION_PUSH_HEAD_WAIT_SECONDS=0 "${TEST_BASH:-bash}" "$impl" \
    --repo acme/widgets --pr 7 --repo-dir "$work" --expected-head "$1" --headline 'fix: adapt widgets' \
    --body-file "$root/body" --delete old.txt --delete obsolete.txt -- 'adaptation notes.txt' 2>&1)
  rc=$?
}
printf 'Why.\n\nDetails.\n' >"$root/body"
printf 'new content\n' >"$work/adaptation notes.txt"

# The uncommitted changes belong to base, so the signed mode requires the checkout at base.
g -C "$work" checkout -q --detach "$base" || fail 'fixture: detach at expected head'
reset false armed
run_signed "$base"
[ "$rc" = 0 ] || fail "16: exit $rc, expected success: $out"
[ "$(calls)" = 'view ready-undo view disable-auto view queue signed-commit view' ] ||
  fail "16: the signed mutation was not fenced and read back ($(calls))"
grep -qxF "FENCED acme/widgets#7 draft=true auto_merge=none head=${base} queue=none" <<<"$out" ||
  fail '16: the confirmed fence was not reported'
grep -qxF "PUSHED acme/widgets#7 ${fix} -> ${branch}" <<<"$out" ||
  fail '16: the signed commit was not reported as pushed'
jq -e --arg head "$base" --arg branch "$branch" '
  (.query | contains("createCommitOnBranch")) and
  (.variables.input == {
    branch: {repositoryNameWithOwner: "acme/widgets", branchName: $branch},
    expectedHeadOid: $head,
    message: {headline: "fix: adapt widgets", body: "Why.\n\nDetails.\n"},
    fileChanges: {
      additions: [{path: "adaptation notes.txt", contents: ("new content\n" | @base64)}],
      deletions: [{path: "old.txt"}, {path: "obsolete.txt"}]
    }
  })' "$state/signed_request" >/dev/null || fail '16: the signed mutation used unexpected input'
expect_untouched 16

# --- 17. a stale checkout or pull request head refuses before changing the pull request -----
reset false armed
g -C "$work" checkout -q --detach "$other" || fail 'fixture: detach at stale head'
run_signed "$base"
[ "$rc" = 1 ] || fail "17a: stale checkout exited $rc, expected refusal: $out"
grep -qF "the checkout is not at ${base}" <<<"$out" || fail '17a: the stale checkout was not named'
[ -z "$(calls)" ] || fail "17a: a stale checkout reached GitHub ($(calls))"
expect_untouched 17a
g -C "$work" checkout -q --detach "$base" || fail 'fixture: detach at expected head'

reset false armed
set_state head "$other"
run_signed "$base"
[ "$rc" = 1 ] || fail "17b: stale pull request head exited $rc, expected refusal: $out"
grep -qF "acme/widgets#7 is at ${other}, not ${base}" <<<"$out" || fail '17b: the stale pull request head was not named'
[ "$(calls)" = view ] || fail "17b: a stale pull request head still changed it ($(calls))"
expect_untouched 17b

# --- 18. a retained queue entry or head movement during the queue read prevents signing -----
reset true none
set_state queued 1
run_signed "$base"
[ "$rc" = 1 ] || fail "18a: queued draft exited $rc, expected refusal: $out"
grep -qF 'dequeue' <<<"$out" || fail '18a: normal dequeue was not named'
[ "$(calls)" = 'view view queue' ] || fail "18a: a retained queue entry reached a mutation ($(calls))"
expect_untouched 18a

reset true none
set_state queue_mode moved
set_state queue_head "$other"
run_signed "$base"
[ "$rc" = 1 ] || fail "18b: head movement exited $rc, expected refusal: $out"
grep -qF 'moved during the merge queue read' <<<"$out" || fail '18b: the head movement was not named'
[ "$(calls)" = 'view view queue' ] || fail "18b: a moved head reached a mutation ($(calls))"
expect_untouched 18b

# --- 19. a failed or unsigned mutation ends UNKNOWN before any claim of success -------------
for mode in unavailable unsigned; do
  reset true none
  set_state signed_mode "$mode"
  run_signed "$base"
  [ "$rc" = 2 ] || fail "19 ($mode): exit $rc, expected UNKNOWN: $out"
  case "$mode" in
    unavailable) reason='GitHub refused the commit, or did not answer' ;;
    unsigned) reason="the signature of ${fix} is not valid" ;;
  esac
  grep -qF "$reason" <<<"$out" || fail "19 ($mode): the signed writer's failure was not named"
  grep -qF 'signed commit did not complete' <<<"$out" || fail "19 ($mode): the helper did not report the failed write"
  [ "$(calls)" = 'view view queue signed-commit' ] ||
    fail "19 ($mode): unexpected calls after the mutation ($(calls))"
  grep -q '^PUSHED ' <<<"$out" && fail "19 ($mode): an unconfirmed signed commit was reported as pushed"
  expect_untouched "19 ($mode)"
done

# --- 20. the signed SHA must become the head of an open draft before the helper succeeds ----
reset true none
set_state signed_mode nofollow
run_signed "$base"
[ "$rc" = 2 ] || fail "20a: a draft that did not show the signed head exited $rc, expected UNKNOWN: $out"
grep -qF "shows ${base} as its head" <<<"$out" || fail '20a: the stale pull request head was not named'
[ "$(calls)" = 'view view queue signed-commit view' ] || fail "20a: unexpected read-back calls ($(calls))"
grep -q '^PUSHED ' <<<"$out" && fail '20a: a commit the pull request does not show was reported as pushed'

reset true none
set_state undraft_on_read 3
run_signed "$base"
[ "$rc" = 2 ] || fail "20b: a pull request no longer a draft exited $rc, expected UNKNOWN: $out"
grep -qF 'no longer an open draft' <<<"$out" || fail '20b: the lost draft state was not named'
[ "$(calls)" = 'view view queue signed-commit view' ] || fail "20b: unexpected read-back calls ($(calls))"
grep -q '^PUSHED ' <<<"$out" && fail '20b: a pull request no longer fenced was reported as pushed'

test_run_completed=1
if [ "$failures" -eq 0 ]; then
  printf 'bot-pr-adaptation-push test: all assertions passed\n'
  exit 0
fi
printf 'bot-pr-adaptation-push test: %d assertion(s) failed\n' "$failures" >&2
exit 1
