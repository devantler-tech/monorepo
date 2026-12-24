#!/usr/bin/env bash
# test-inputs: .claude/scripts/business-site-ci.test.sh .github/workflows/ci.yaml .gitmodules
# test-inputs: applications/business-site
#
# Self-test for run-affected-tests.sh, against a throwaway git repository whose workflow
# gates three test scripts behind three paths-filter filters.
#
# What it pins:
#   - selection follows the workflow: a change hits only the filters whose globs match it
#   - a change no filter matches selects nothing (the negative control), and still exits 0
#   - `**/` also matches at the repository root, as dorny/paths-filter does
#   - an embedded **/ also matches zero directories
#   - a step's working-directory resolves the script path, and the script runs from it
#   - a failing script makes the run exit 1 and prints its log tail
#   - a script past --timeout is killed and reported TIMEOUT, not left running — even when it
#     exits 0 on TERM
#   - an unreadable workflow or a missing merge base is exit 2, never a clean pass
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
runner="${here}/run-affected-tests.sh"
tmp="$(mktemp -d)"
test_run_completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "${tmp}"
  if [ "${test_run_completed}" != 1 ]; then
    echo "run-affected-tests.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
fails=0
ok() { printf 'ok: %s\n' "$1"; }
bad() {
  printf 'FAIL: %s\n' "$1"
  fails=$((fails + 1))
}

repo="${tmp}/repo"
mkdir -p "${repo}/.github/workflows" "${repo}/scripts" "${repo}/docs/scripts" "${repo}/other"
cd "${repo}" || exit 2
git init -q -b main
git config user.email t@example.invalid
git config user.name test
git config commit.gpgsign false

cat >.github/workflows/ci.yaml <<'EOF'
on: pull_request
jobs:
  changes:
    runs-on: ubuntu-latest
    steps:
      - uses: dorny/paths-filter@0000000000000000000000000000000000000000
        id: filter
        with:
          filters: |
            alpha:
              - 'scripts/alpha*'
            beta:
              - 'scripts/beta*'
              - '**/*.beta'
            gamma:
              - 'docs/**'
  test-alpha:
    needs: changes
    if: needs.changes.outputs.alpha == 'true'
    runs-on: ubuntu-latest
    steps:
      - run: bash scripts/alpha.test.sh
  test-beta:
    needs: changes
    if: needs.changes.outputs.beta == 'true' && github.event_name == 'pull_request'
    runs-on: ubuntu-latest
    steps:
      - run: |
          echo setup
          bash scripts/beta.test.sh
  test-gamma:
    needs: changes
    if: needs.changes.outputs.gamma == 'true'
    runs-on: ubuntu-latest
    steps:
      - working-directory: docs
        run: ./scripts/gamma.test.sh
  ungated:
    runs-on: ubuntu-latest
    steps:
      - run: bash scripts/always.test.sh
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >scripts/alpha.test.sh
printf '#!/usr/bin/env bash\necho beta-broke-here; exit 3\n' >scripts/beta.test.sh
printf '#!/usr/bin/env bash\nsleep 30\n' >docs/scripts/gamma.test.sh
printf '#!/usr/bin/env bash\nexit 0\n' >scripts/always.test.sh
chmod +x scripts/alpha.test.sh scripts/beta.test.sh docs/scripts/gamma.test.sh scripts/always.test.sh
: >other/readme.txt
sed '/^  ungated:/,$d' .github/workflows/ci.yaml >.github/workflows/gated-only.yaml
# A second workflow for the two hostile cases: a job naming a script that does not exist,
# and a script that ignores TERM.
cat >.github/workflows/extra.yaml <<'EOF'
jobs:
  changes:
    steps:
      - uses: dorny/paths-filter@0000000000000000000000000000000000000000
        with:
          filters: |
            ghost:
              - 'missing/**'
            stubborn:
              - 'stubborn/**'
            nested:
              - 'conf/**/*.json'
            graceful:
              - 'graceful/**'
            wdcheck:
              - 'wdcheck/**'
  test-ghost:
    if: needs.changes.outputs.ghost == 'true'
    steps:
      - run: bash scripts/ghost.test.sh
  test-stubborn:
    if: needs.changes.outputs.stubborn == 'true'
    steps:
      - run: bash scripts/stubborn.test.sh
  test-nested:
    if: needs.changes.outputs.nested == 'true'
    steps:
      - run: bash scripts/nested.test.sh
  test-graceful:
    if: needs.changes.outputs.graceful == 'true'
    steps:
      - run: bash scripts/graceful.test.sh
  test-wdcheck:
    if: needs.changes.outputs.wdcheck == 'true'
    steps:
      - working-directory: docs
        run: bash scripts/where.test.sh
EOF
printf "trap '' TERM\nsleep 60\n" >scripts/stubborn.test.sh
printf 'exit 0\n' >scripts/nested.test.sh
# Exits cleanly on TERM, so only the deadline itself can mark it as timed out.
printf "trap 'exit 0' TERM\nsleep 60\n" >scripts/graceful.test.sh
# Passes only when launched from the step's working-directory, as CI launches it.
cat >docs/scripts/where.test.sh <<'EOF'
[ "$(basename "$PWD")" = docs ] || { echo "ran from $PWD"; exit 4; }
EOF
mkdir -p missing stubborn conf graceful wdcheck
git add -A && git commit -q -m base

run() { "${runner}" --root "${repo}" --base main --ci-file .github/workflows/ci.yaml "$@"; }

# --- selection -----------------------------------------------------------------------------
git switch -q -c work
: >other/notes.txt
out="$(run --list)"
rc=$?
if [ "${rc}" -eq 0 ] && [ "$(printf '%s\n' "${out}" | grep '\.test\.sh')" = "scripts/always.test.sh" ]; then
  ok "an unrelated change selects only the job CI runs on every change"
else bad "an unrelated change selected: ${out} (rc=${rc})"; fi
out="$(run --ci-file .github/workflows/gated-only.yaml)"
rc=$?
if [ "${rc}" -eq 0 ] && grep -q 'no affected test scripts' <<<"${out}"; then
  ok "an empty selection exits 0 and says so"
else bad "empty selection: ${out} (rc=${rc})"; fi

printf 'x\n' >>scripts/alpha.test.sh
out="$(run --list)"
if [ "$(printf '%s\n' "${out}" | grep '\.test\.sh')" = "scripts/alpha.test.sh
scripts/always.test.sh" ]; then
  ok "a change to alpha selects alpha and the always-run job only"
else bad "alpha selection: ${out}"; fi
git checkout -q -- scripts/alpha.test.sh

: >root.beta
out="$(run --list)"
if grep -qx 'scripts/beta.test.sh' <<<"${out}"; then
  ok "a leading **/ matches a file at the repository root"
else bad "root **/ match: ${out}"; fi
rm -f root.beta

# git quotes non-ASCII paths by default, which would make them match no filter.
nonascii="scripts/alpha-$(printf '\303\270').md"
: >"${nonascii}"
out="$(run --list)"
if grep -qx 'scripts/alpha.test.sh' <<<"${out}"; then
  ok "a non-ASCII changed path still matches its filter"
else bad "non-ASCII path: ${out}"; fi
rm -f "${nonascii}"

: >docs/page.md
out="$(run --list)"
if grep -qx 'docs/scripts/gamma.test.sh' <<<"${out}"; then
  ok "a step working-directory resolves the script path"
else bad "working-directory resolution: ${out}"; fi
rm -f docs/page.md

out="$(run --list --all)"
if [ "$(printf '%s\n' "${out}" | grep -c '\.test\.sh')" -eq 4 ]; then
  ok "--all selects every script a CI job runs"
else bad "--all selection: ${out}"; fi

# --- execution -----------------------------------------------------------------------------
printf 'x\n' >>scripts/beta.test.sh
out="$(run)"
rc=$?
if [ "${rc}" -eq 1 ] && grep -q '^FAIL .*scripts/beta.test.sh' <<<"${out}" &&
  grep -q 'beta-broke-here' <<<"${out}"; then
  ok "a failing script exits 1 and shows its log tail"
else bad "failing script: ${out} (rc=${rc})"; fi
git checkout -q -- scripts/beta.test.sh

: >docs/page.md
start="$(date +%s)"
out="$(run --timeout 2)"
rc=$?
took=$(($(date +%s) - start))
if [ "${rc}" -eq 1 ] && grep -q '^TIMEOUT' <<<"${out}" && [ "${took}" -lt 20 ]; then
  ok "a script past --timeout is killed and reported TIMEOUT (${took}s)"
else bad "timeout: ${out} (rc=${rc}, took=${took}s)"; fi
rm -f docs/page.md

printf 'x\n' >>scripts/alpha.test.sh
out="$(run)"
rc=$?
if [ "${rc}" -eq 0 ] && grep -q '^PASS .*scripts/alpha.test.sh' <<<"${out}"; then
  ok "a passing selection exits 0"
else bad "passing run: ${out} (rc=${rc})"; fi
git checkout -q -- scripts/alpha.test.sh

# Reproduce cancellation reaching the watchdog's sleep before its shell. The real runner must
# not interpret that interrupted sleep as expiry, even when the shell survives the cancellation.
timer_bin="${tmp}/timer-bin"
timer_state="${tmp}/timer-state"
mkdir "${timer_bin}" "${timer_state}"
cat >"${timer_bin}/sleep" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
printf '%s %s\n' "$PPID" "$$" > "$AFFECTED_TIMER_STATE/ids"
[ "${AFFECTED_TIMER_FAIL:-0}" != 1 ] || exit 2
if [ "${AFFECTED_TIMER_ORPHAN:-0}" = 1 ]; then
  exec /bin/sleep 120
fi
trap 'exit 143' TERM
limit=0
while [ "$limit" -lt 500 ]; do /bin/sleep 0.01; limit=$((limit + 1)); done
exit 2
EOF
chmod +x "${timer_bin}/sleep"
cat >"${tmp}/cancel-order.bash" <<'EOF'
kill() {
  local leader sleeper
  if [ "$#" -eq 3 ] && [ "$1" = -TERM ] && [ "$2" = -- ] &&
     [ -s "$AFFECTED_TIMER_STATE/ids" ]; then
    IFS=' ' read -r leader sleeper < "$AFFECTED_TIMER_STATE/ids"
    if [ "$3" = "-$leader" ]; then
      if [ "${AFFECTED_TIMER_ORPHAN:-0}" = 1 ]; then
        builtin kill -TERM "$leader"
      else
        builtin kill -TERM "$sleeper"
      fi
      return
    fi
  fi
  builtin kill "$@"
}
EOF
cat >scripts/alpha.test.sh <<'EOF'
#!/usr/bin/env bash
attempt=0
while [ ! -s "$AFFECTED_TIMER_STATE/ids" ]; do
  attempt=$((attempt + 1))
  [ "$attempt" -lt 500 ] || exit 2
  /bin/sleep 0.01
done
exit 0
EOF
out="$(PATH="${timer_bin}:$PATH" BASH_ENV="${tmp}/cancel-order.bash" \
  AFFECTED_TIMER_STATE="$timer_state" "${runner}" --root "$repo" --base main \
  --ci-file .github/workflows/gated-only.yaml --timeout 30)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^PASS .*scripts/alpha.test.sh' <<<"$out" &&
  ! grep -q '^TIMEOUT' <<<"$out"; then
  ok "cancelling a completed test's sleep cannot invent a timeout"
else bad "cancelled watchdog: $out (rc=$rc)"; fi

# Cancellation on macOS can reach the watchdog shell during a fork and leave its sleep behind.
# Keep that child alive and require the caller's command substitution to finish anyway.
rm -f "${timer_state}/ids"
(
  out="$(PATH="${timer_bin}:$PATH" BASH_ENV="${tmp}/cancel-order.bash" \
    AFFECTED_TIMER_ORPHAN=1 AFFECTED_TIMER_STATE="$timer_state" "${runner}" --root "$repo" \
    --base main --ci-file .github/workflows/gated-only.yaml --timeout 30)"
  rc=$?
  printf '%s\n' "$out"
  : >"${timer_state}/captured"
  exit "$rc"
) >"${timer_state}/output" 2>&1 &
capture_pid=$!
for ((attempt = 0; attempt < 250; attempt++)); do
  [ ! -e "${timer_state}/captured" ] || break
  /bin/sleep 0.02
done
captured_before_cleanup=0
if [ -e "${timer_state}/captured" ]; then captured_before_cleanup=1; fi
sleeper_still_running=0
if IFS=' ' read -r _ sleeper <"${timer_state}/ids" && kill -TERM "$sleeper" 2>/dev/null; then
  sleeper_still_running=1
fi
wait "$capture_pid"
rc=$?
if [ "$captured_before_cleanup" -eq 1 ] && [ "$sleeper_still_running" -eq 1 ] && [ "$rc" -eq 0 ] &&
  grep -q '^PASS .*scripts/alpha.test.sh' "${timer_state}/output"; then
  ok "a cancelled watchdog's sleeping child cannot hold the caller's output open"
else bad "command substitution waited for the cancelled watchdog: $(cat "${timer_state}/output")"; fi

# A broken timer is different from intentional cancellation: stop the actual process group and
# report UNKNOWN instead of silently running a test without its deadline or calling it timed out.
printf '#!/usr/bin/env bash\n/bin/sleep 30\n' >scripts/alpha.test.sh
rm -f "${timer_state}/ids"
out="$(PATH="${timer_bin}:$PATH" AFFECTED_TIMER_FAIL=1 AFFECTED_TIMER_STATE="$timer_state" \
  "${runner}" --root "$repo" --base main --ci-file .github/workflows/gated-only.yaml \
  --timeout 30)"
rc=$?
if [ "$rc" -eq 2 ] && grep -q '^UNKNOWN .*scripts/alpha.test.sh' <<<"$out"; then
  ok "an unexpected timer failure stops the test and reports UNKNOWN"
else bad "broken watchdog: $out (rc=$rc)"; fi
git checkout -q -- scripts/alpha.test.sh

# A suite may declare a measured deadline in its initial comment header.
cat >scripts/alpha.test.sh <<'EOF'
#!/usr/bin/env bash
# test-timeout-seconds: 1
sleep 3
EOF
out="$(run)"
rc=$?
if [ "$rc" -eq 1 ] && grep -q '^TIMEOUT .*scripts/alpha.test.sh' <<<"$out"; then
  ok "a suite header sets its deadline without extra flags"
else bad "declared deadline: $out (rc=$rc)"; fi
out="$(run --timeout 5)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^PASS .*scripts/alpha.test.sh' <<<"$out"; then
  ok "an explicit --timeout overrides a suite declaration"
else bad "explicit deadline override: $out (rc=$rc)"; fi

# A long opening license/comment block is still one complete header.
{
  printf '#!/usr/bin/env bash\n'
  padding=0
  while [ "$padding" -lt 45 ]; do
    printf '# Header line %s\n' "$padding"
    padding=$((padding + 1))
  done
  printf '# test-timeout-seconds: 1\nsleep 3\n'
} >scripts/alpha.test.sh
out="$(run)"
rc=$?
if [ "$rc" -eq 1 ] && grep -q '^TIMEOUT .*scripts/alpha.test.sh' <<<"$out"; then
  ok "a deadline after a long opening comment is still observed"
else bad "complete opening header: $out (rc=$rc)"; fi

for declaration in '0' 'soon' '3601' '01' $'2\n# test-timeout-seconds: 3'; do
  printf '#!/usr/bin/env bash\n# test-timeout-seconds: %s\necho started > "%s"\n' \
    "$declaration" "$tmp/deadline-started" >scripts/alpha.test.sh
  rm -f "$tmp/deadline-started"
  out="$(run 2>&1)"
  rc=$?
  if [ "$rc" -eq 2 ] && [ ! -e "$tmp/deadline-started" ] &&
    grep -q 'invalid test-timeout-seconds' <<<"$out"; then
    ok "invalid or repeated deadline is UNKNOWN before execution: $declaration"
  else bad "invalid declaration: $out (rc=$rc)"; fi
done
git checkout -q -- scripts/alpha.test.sh

: >stubborn/x
start="$(date +%s)"
out="$(run --ci-file .github/workflows/extra.yaml --timeout 2 2>&1)"
rc=$?
took=$(($(date +%s) - start))
if [ "${rc}" -eq 1 ] && grep -q '^TIMEOUT' <<<"${out}" && [ "${took}" -lt 20 ]; then
  ok "a script that ignores TERM is killed after the grace period (${took}s)"
else bad "TERM-ignoring script: ${out} (rc=${rc}, took=${took}s)"; fi
rm -f stubborn/x

: >conf/settings.json
out="$(run --ci-file .github/workflows/extra.yaml --list 2>&1)"
if grep -qx 'scripts/nested.test.sh' <<<"${out}"; then
  ok "an embedded **/ also matches zero directories"
else bad "embedded **/ zero-depth match: ${out}"; fi
rm -f conf/settings.json

: >graceful/x
out="$(run --ci-file .github/workflows/extra.yaml --timeout 2 2>&1)"
rc=$?
if [ "${rc}" -eq 1 ] && grep -q '^TIMEOUT .*scripts/graceful.test.sh' <<<"${out}"; then
  ok "a script that exits 0 on TERM at the deadline is still reported TIMEOUT"
else bad "clean exit on TERM: ${out} (rc=${rc})"; fi
rm -f graceful/x

: >wdcheck/x
out="$(run --ci-file .github/workflows/extra.yaml 2>&1)"
rc=$?
if [ "${rc}" -eq 0 ] && grep -q '^PASS .*docs/scripts/where.test.sh' <<<"${out}"; then
  ok "a script runs from its step's working-directory"
else bad "working-directory launch: ${out} (rc=${rc})"; fi
rm -f wdcheck/x

chmod -x docs/scripts/gamma.test.sh
: >docs/page.md
out="$(run 2>&1)"
rc=$?
if [ "${rc}" -eq 1 ] && grep -q '^FAIL .*docs/scripts/gamma.test.sh' <<<"${out}"; then
  ok "a directly-invoked script without executable bit fails"
else bad "unexecutable direct script did not fail: ${out} (rc=${rc})"; fi
chmod +x docs/scripts/gamma.test.sh
rm -f docs/page.md

# --- cannot tell ---------------------------------------------------------------------------
: >missing/x
out="$(run --ci-file .github/workflows/extra.yaml --list 2>&1)"
rc=$?
if [ "${rc}" -eq 2 ] && grep -q 'scripts/ghost.test.sh' <<<"${out}"; then
  ok "a selected script that does not exist is exit 2 and named"
else bad "missing script: ${out} (rc=${rc})"; fi
rm -f missing/x

cat >.github/workflows/fallback.yaml <<'EOF'
jobs:
  changes:
    steps:
      - uses: dorny/paths-filter@0000000000000000000000000000000000000000
        with:
          filters: |
            fb:
              - 'fb/**'
  test-fb:
    if: needs.changes.outputs.fb == 'true'
    steps:
      - working-directory: docs
        run: bash scripts/rootonly.test.sh
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >scripts/rootonly.test.sh
chmod +x scripts/rootonly.test.sh
mkdir -p fb && : >fb/x
out="$(run --ci-file .github/workflows/fallback.yaml --list 2>&1)"
rc=$?
if [ "${rc}" -eq 2 ] && grep -q 'scripts/rootonly.test.sh (working-directory docs)' <<<"${out}"; then
  ok "a script absent from a step working-directory does not fall back to root"
else bad "root fallback occurred: ${out} (rc=${rc})"; fi
rm -rf fb .github/workflows/fallback.yaml scripts/rootonly.test.sh

# A job that lints a test before running it through bash (#3629): the runner must run it the
# way the running step does, not the way the lint step names it. The script has no execute
# bit, so running it directly would fail where CI passes.
cat >.github/workflows/lintfirst.yaml <<'EOF'
jobs:
  changes:
    steps:
      - uses: dorny/paths-filter@0000000000000000000000000000000000000000
        with:
          filters: |
            lf:
              - 'lf/**'
            lo:
              - 'lo/**'
  test-lf:
    if: needs.changes.outputs.lf == 'true'
    steps:
      - run: shellcheck scripts/lintfirst.test.sh
      - run: bash scripts/lintfirst.test.sh
  test-lo:
    if: needs.changes.outputs.lo == 'true'
    steps:
      - run: shellcheck scripts/lintonly.test.sh
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >scripts/lintfirst.test.sh
printf '#!/usr/bin/env bash\nexit 0\n' >scripts/lintonly.test.sh
chmod -x scripts/lintfirst.test.sh scripts/lintonly.test.sh
mkdir -p lf lo && : >lf/x
out="$(run --ci-file .github/workflows/lintfirst.yaml 2>&1)"
rc=$?
if [ "${rc}" -eq 0 ] && grep -q '^PASS .*scripts/lintfirst.test.sh' <<<"${out}"; then
  ok "a test linted before its bash step runs through bash"
else bad "lint step chose how to run the test: ${out} (rc=${rc})"; fi
rm -f lf/x && : >lo/x
out="$(run --ci-file .github/workflows/lintfirst.yaml --list 2>&1)"
rc=$?
if [ "${rc}" -eq 2 ] && grep -q 'cannot tell how CI runs' <<<"${out}" &&
  grep -q 'scripts/lintonly.test.sh' <<<"${out}"; then
  ok "a test the selected jobs only name, never run, is exit 2 and named"
else bad "lint-only test was not exit 2: ${out} (rc=${rc})"; fi
rm -rf lf lo .github/workflows/lintfirst.yaml scripts/lintfirst.test.sh scripts/lintonly.test.sh

cat >.github/workflows/negcond.yaml <<'EOF'
jobs:
  changes:
    steps:
      - uses: dorny/paths-filter@0000000000000000000000000000000000000000
        with:
          filters: |
            nc:
              - 'nc/**'
  test-nc:
    if: needs.changes.outputs.nc != 'true'
    steps:
      - run: bash scripts/always.test.sh
EOF
mkdir -p nc && : >nc/x
out="$(run --ci-file .github/workflows/negcond.yaml --list 2>&1)"
rc=$?
if [ "${rc}" -eq 2 ]; then
  ok "unsupported negative condition != 'true' is exit 2"
else bad "negative condition was not exit 2: ${out} (rc=${rc})"; fi
rm -rf nc .github/workflows/negcond.yaml

cat >.github/workflows/badfilter.yaml <<'EOF'
jobs:
  changes:
    steps:
      - uses: dorny/paths-filter@0000000000000000000000000000000000000000
        with:
          filters: |
            bad: 12345
  test-bad:
    if: needs.changes.outputs.bad == 'true'
    steps:
      - run: bash scripts/always.test.sh
EOF
mkdir -p bad && : >bad/x
out="$(run --ci-file .github/workflows/badfilter.yaml --list 2>&1)"
rc=$?
if [ "${rc}" -eq 2 ]; then
  ok "unsupported filter shape is exit 2"
else bad "bad filter shape was not exit 2: ${out} (rc=${rc})"; fi
rm -rf bad .github/workflows/badfilter.yaml

"${runner}" --root "${repo}" --base main --ci-file missing.yaml --list >/dev/null 2>&1
if [ $? -eq 2 ]; then ok "an unreadable workflow is exit 2"; else bad "unreadable workflow was not exit 2"; fi
"${runner}" --root "${repo}" --base no-such-ref --list >/dev/null 2>&1
if [ $? -eq 2 ]; then ok "a missing merge base is exit 2"; else bad "missing merge base was not exit 2"; fi
"${runner}" --root "${repo}" --timeout 0 --list >/dev/null 2>&1
if [ $? -eq 2 ]; then ok "a zero timeout is rejected"; else bad "a zero timeout was accepted"; fi

# --- convention selection (monorepo#5052) --------------------------------------------------
conv="${tmp}/conv"
mkdir -p "${conv}/.claude/scripts/x-go" "${conv}/.claude/scripts/z-go" "${conv}/docs" "${conv}/other" "${conv}/.github/workflows"
cd "${conv}" || exit 2
git init -q -b main
git config user.email t@example.invalid
git config user.name test
git config commit.gpgsign false
printf 'on: pull_request\njobs: {}\n' >.github/workflows/ci.yaml
printf '#!/usr/bin/env bash\n# test-inputs: docs/**\n# test-inputs: other/one.txt\nexit 0\n' >.claude/scripts/x.test.sh
printf '#!/usr/bin/env bash\nexit 0\n' >.claude/scripts/x.sh
printf 'module x\n\ngo 1.22\n' >.claude/scripts/x-go/go.mod
printf 'module z\n\ngo 1.22\n\n// test-inputs: other/two.txt\n' >.claude/scripts/z-go/go.mod
: >docs/a.md
: >other/one.txt
: >other/two.txt
: >other/three.txt
git add -A && git commit -q -m base
conv_list() { "${runner}" --root "${conv}" --base main --list 2>/dev/null | grep -v ': changed=' | tr '\n' ' '; }
conv_is() {
  local got
  got="$(conv_list)"
  if [ "${got}" = "$1" ]; then ok "$2"; else bad "$2 (got: ${got})"; fi
}
echo x >>.claude/scripts/x.sh
conv_is ".claude/scripts/x.test.sh go:.claude/scripts/x-go " "convention: a sibling script selects its test and module"
git checkout -q -- . && echo x >>docs/a.md
conv_is ".claude/scripts/x.test.sh go:.claude/scripts/x-go " "convention: a declared input selects the test and its sibling module"
git checkout -q -- . && echo x >>other/one.txt
conv_is ".claude/scripts/x.test.sh go:.claude/scripts/x-go " "convention: a second test-inputs line is read"
git checkout -q -- . && echo x >>other/two.txt
conv_is "go:.claude/scripts/z-go " "convention: a go.mod test-inputs line selects its module"
git checkout -q -- . && echo x >>other/three.txt
conv_is "" "convention: an undeclared file selects nothing"
git checkout -q -- . && printf 'package z\n' >.claude/scripts/z-go/z.go
conv_is "go:.claude/scripts/z-go " "convention: a Go module change selects its go test"
json="$("${runner}" --root "${conv}" --base main --convention --list-json 2>/dev/null)"
if jq -e 'length == 1 and .[0].how == "go" and .[0].path == "go:.claude/scripts/z-go" and .[0].timeout == 900' <<<"${json}" >/dev/null; then
  ok "--list-json prints the selection as JSON on stdout, with the Go deadline"
else
  bad "--list-json printed: ${json}"
fi
rm -f .claude/scripts/z-go/z.go
if [ "$("${runner}" --root "${conv}" --base main --convention --all --list 2>/dev/null | grep -vc ": changed=")" = 3 ]; then
  ok "convention --all selects every test and module"
else
  bad "convention --all miscounted"
fi
rm .claude/scripts/x.test.sh .claude/scripts/z-go/go.mod
echo x >>docs/a.md
conv_is "" "convention accepts unstaged removals of a shell test and a Go module"
git checkout -q -- .

# The matrix must cover each selected suite exactly once, including Go modules. A suite
# with a dedicated worker must also stay off the shared workers when it is selected.
shadow_run() { "${runner}" --root "${conv}" --base main --convention "$@"; }
if isolated="$(shadow_run --all --shard 1/3 --isolate .claude/scripts/x.test.sh --list-json)" &&
  shared_one="$(shadow_run --all --shard 2/3 --isolate .claude/scripts/x.test.sh --list-json)" &&
  shared_two="$(shadow_run --all --shard 3/3 --isolate .claude/scripts/x.test.sh --list-json)" &&
  jq -n -e --argjson isolated "${isolated}" --argjson first "${shared_one}" --argjson second "${shared_two}" '
    ($isolated | map(.path)) == [".claude/scripts/x.test.sh"] and
    ($first | map(.path)) == ["go:.claude/scripts/x-go"] and
    ($second | map(.path)) == ["go:.claude/scripts/z-go"]
  ' >/dev/null; then
  ok "convention shards cover every selected suite once and keep isolated suites separate"
else
  bad "convention shard inventory differs from the unsharded inventory"
fi

# A large suite usually runs long, so the smaller ones go to the other worker.
for size in 1 2 3; do printf '#!/usr/bin/env bash\nexit 0\n' >".claude/scripts/small-${size}.test.sh"; done
{
  printf '#!/usr/bin/env bash\nexit 0\n'
  printf '# padding %01000d\n' 1 2 3 4 5 6 7 8 9
} >.claude/scripts/a-large.test.sh
if whole="$(shadow_run --all --list-json 2>/dev/null)" &&
  first="$(shadow_run --all --shard 1/2 --list-json 2>/dev/null)" &&
  second="$(shadow_run --all --shard 2/2 --list-json 2>/dev/null)" &&
  jq -n -e --argjson whole "${whole}" --argjson first "${first}" --argjson second "${second}" '
    ($first | map(.path)) == [".claude/scripts/a-large.test.sh"] and
    ($first + $second | map(.path) | sort) == ($whole | map(.path) | sort) and ($whole | length) == 7
  ' >/dev/null; then
  ok "shards balance the suites by size and still cover each one once"
else
  bad "size balance: first=${first} second=${second}"
fi
rm -f .claude/scripts/small-?.test.sh .claude/scripts/a-large.test.sh

# A dedicated suite that is not selected must not keep a worker idle.
printf 'package z\n' >.claude/scripts/z-go/idle.go
if first="$(shadow_run --shard 1/2 --isolate .claude/scripts/x.test.sh --list-json 2>/dev/null)" &&
  second="$(shadow_run --shard 2/2 --isolate .claude/scripts/x.test.sh --list-json 2>/dev/null)" &&
  jq -n -e --argjson first "${first}" --argjson second "${second}" '
    ($first | map(.path)) == ["go:.claude/scripts/z-go"] and $second == []
  ' >/dev/null; then
  ok "an unselected dedicated suite leaves its worker to the shared suites"
else
  bad "unselected dedicated suite: first=${first} second=${second}"
fi
rm -f .claude/scripts/z-go/idle.go

if run_log="$(shadow_run --all --shard 1/3 --isolate .claude/scripts/x.test.sh 2>&1)" &&
  grep -q '^PASS .*scripts/x.test.sh$' <<<"${run_log}" &&
  ! grep -q 'go:.claude/scripts' <<<"${run_log}"; then
  ok "the runner executes only the selected shard"
else
  bad "isolated shard execution: ${run_log}"
fi

out="$(shadow_run --all --shard 4/3 --list-json 2>&1)"
rc=$?
if [ "${rc}" -eq 2 ] && grep -q 'shard index exceeds total' <<<"${out}"; then
  ok "an out-of-range shard cannot look like an empty successful selection"
else
  bad "invalid shard: ${out} (rc=${rc})"
fi
# A test-inputs line below the first command would be ignored, so the whole run refuses it.
printf '#!/usr/bin/env bash\necho body\n# test-inputs: other/**\nexit 0\n' >.claude/scripts/y.test.sh
"${runner}" --root "${conv}" --base main --convention --list >/dev/null 2>&1
if [ $? -eq 2 ]; then ok "convention: a misplaced test-inputs line is exit 2"; else bad "a misplaced test-inputs line was accepted"; fi
rm -f .claude/scripts/y.test.sh
printf '#!/usr/bin/env bash\n# test-inputs:other/**\nexit 0\n' >.claude/scripts/y.test.sh
"${runner}" --root "${conv}" --base main --convention --list >/dev/null 2>&1
if [ $? -eq 2 ]; then ok "convention: a malformed test-inputs line is exit 2"; else bad "a malformed test-inputs line was accepted"; fi
rm -f .claude/scripts/y.test.sh
cp .claude/scripts/z-go/go.mod "${tmp}/z.mod" && printf '//test-inputs: docs/**\n' >>.claude/scripts/z-go/go.mod
"${runner}" --root "${conv}" --base main --convention --list >/dev/null 2>&1
if [ $? -eq 2 ]; then ok "convention: a malformed go.mod test-inputs line is exit 2"; else bad "a malformed go.mod test-inputs line was accepted"; fi
cp "${tmp}/z.mod" .claude/scripts/z-go/go.mod
"${runner}" --root "${conv}" --base no-such-ref --convention --list >/dev/null 2>&1
if [ $? -eq 2 ]; then ok "convention: a missing merge base is exit 2"; else bad "convention missing merge base was not exit 2"; fi
cd "${repo}" || exit 2

test_run_completed=1
if [ "${fails}" -eq 0 ]; then
  echo "PASS: run-affected-tests selects what CI selects, and fails closed"
  exit 0
fi
echo "FAIL: ${fails} case(s)"
exit 1
