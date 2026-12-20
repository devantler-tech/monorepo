#!/usr/bin/env bash
# test-inputs: .claude/scripts/go-helper-build.sh
#
# Self-test for portal-view.sh, the launcher of portal-view-go/ (monorepo#5487). The Go module's
# own tests drive real headless Chrome against fixture servers with a fictional credential. This
# test covers the launcher: it must build the program, pass the arguments through and keep the
# program's exit code, and every refusal must happen before any network access, print nothing to
# stdout and never echo the credential.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/portal-view.sh"
tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "portal-view.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT

pass=0
fail=0
secret='fictional-launcher-secret-91b2'

check() { # check <name> <expected-exit> <actual-exit> <stdout-file> <stderr-file> [stderr-needle]
  local name="$1" want="$2" got="$3" out="$4" err="$5" needle="${6:-}"
  if [ "$want" != "$got" ]; then
    printf 'FAIL %s: expected exit %s, got %s\n%s\n' "$name" "$want" "$got" "$(cat "$err")" >&2
    fail=$((fail + 1))
    return
  fi
  if [ -s "$out" ]; then
    printf 'FAIL %s: a refusal printed to stdout\n' "$name" >&2
    fail=$((fail + 1))
    return
  fi
  if grep -qF -- "$secret" "$out" "$err"; then
    printf 'FAIL %s: the credential reached the output\n' "$name" >&2
    fail=$((fail + 1))
    return
  fi
  if [ -n "$needle" ] && ! grep -qF -- "$needle" "$err"; then
    printf 'FAIL %s: stderr missing %q\n  got: %s\n' "$name" "$needle" "$(cat "$err")" >&2
    fail=$((fail + 1))
    return
  fi
  printf 'ok   %s\n' "$name"
  pass=$((pass + 1))
}

run_case() { # run_case <name> <expected-exit> <stderr-needle> -- <env and args...>
  local name="$1" want="$2" needle="$3" rc=0
  shift 4
  env -u PORTAL_VIEW_CREDENTIAL_FILE "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
  check "$name" "$want" "$rc" "$tmp/out" "$tmp/err" "$needle"
}

printf '%s\n' "$secret" >"$tmp/private"
chmod 600 "$tmp/private"
printf '%s\n' "$secret" >"$tmp/shared"
chmod 644 "$tmp/shared"

run_case 'no route prints the usage and is UNKNOWN' 2 'usage: portal-view.sh' -- \
  bash "$script"
run_case 'an unknown flag is UNKNOWN' 2 'usage: portal-view.sh' -- \
  bash "$script" --no-such-flag /portal
run_case 'an absolute URL is not a route' 2 'route' -- \
  bash "$script" --credential-file "$tmp/private" https://evil.example/
run_case 'a protocol-relative URL is not a route' 2 'route' -- \
  bash "$script" --credential-file "$tmp/private" //evil.example/x
run_case 'a plain-http portal is refused' 2 'https' -- \
  bash "$script" --credential-file "$tmp/private" --portal http://portal.example /portal
run_case 'no credential file is UNKNOWN' 2 'credential' -- \
  bash "$script" /portal
run_case 'a credential readable by others is refused' 2 'readable by others' -- \
  bash "$script" --credential-file "$tmp/shared" /portal
# The issuer is a closed loopback port, so a refusal that reached the network fails fast.
run_case 'an unreachable issuer is UNKNOWN and quotes no secret' 2 'unreachable' -- \
  bash "$script" --credential-file "$tmp/private" --issuer http://127.0.0.1:9 --portal http://127.0.0.1:9 /portal
run_case 'the credential file comes from the environment' 2 'readable by others' -- \
  env PORTAL_VIEW_CREDENTIAL_FILE="$tmp/shared" bash "$script" /portal

if bash "$script" >/dev/null 2>&1; then
  printf 'FAIL the launcher reported success with no route\n' >&2
  fail=$((fail + 1))
else
  printf 'ok   the launcher keeps a failing exit code\n'
  pass=$((pass + 1))
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
completed=1
[ "$fail" -eq 0 ]
