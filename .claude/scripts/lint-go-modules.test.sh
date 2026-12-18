#!/usr/bin/env bash
# test-inputs: .mega-linter.yml
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d)
finished=0
cleanup() {
  local status=$?
  rm -rf -- "$tmp" || status=1
  if ((finished == 0 && status == 0)); then
    echo "Go module lint test aborted before finishing" >&2
    status=1
  fi
  exit "$status"
}
trap cleanup EXIT

fixture="$tmp/source"
mkdir -p "$fixture/first" "$fixture/second module" "$fixture/untracked" "$tmp/bin"
git -C "$fixture" init -q
touch "$fixture/first/go.mod" "$fixture/second module/go.mod" "$fixture/untracked/go.mod"
git -C "$fixture" add -- first/go.mod 'second module/go.mod'

cat >"$tmp/bin/golangci-lint" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == --version ]]; then
  printf 'golangci-lint 2.x\n'
  exit
fi
[[ $GOWORK == off && $GOTOOLCHAIN == auto ]]
[[ $# == 3 && $1 == run && $2 == -c && $3 == '/rules/go lint.yml' ]]
printf 'checked %s\n' "${PWD##*/}"
if [[ ${PWD##*/} == first ]]; then
  exit "$FIRST_STATUS"
fi
exit "$SECOND_STATUS"
STUB
chmod +x "$tmp/bin/golangci-lint"
export PATH="$tmp/bin:$PATH"
cd "$fixture"

check_result() {
  local expected=$1 first=$2 second=$3 result=0
  FIRST_STATUS="$first" SECOND_STATUS="$second" \
    bash "$here/lint-go-modules.sh" run -c '/rules/go lint.yml' >"$tmp/result" 2>&1 ||
    result=$?
  if [[ $result != "$expected" ]]; then
    cat "$tmp/result" >&2
    printf 'Expected status %s, got %s\n' "$expected" "$result" >&2
    exit 1
  fi
}

test "$(bash "$here/lint-go-modules.sh" --version)" = 'golangci-lint 2.x'
check_result 0 0 0
test "$(sed -n '/^checked /p' "$tmp/result")" = $'checked first\nchecked second module'
check_result 1 1 0
grep -Fxq 'checked second module' "$tmp/result"
check_result 3 1 3
grep -Fxq 'checked second module' "$tmp/result"

rm -- first/go.mod
check_result 2 0 0
grep -Fxq 'Cannot read tracked Go module first/go.mod' "$tmp/result"
grep -Fxq 'checked second module' "$tmp/result"

mkdir "$tmp/empty"
git -C "$tmp/empty" init -q
cd "$tmp/empty"
check_result 2 0 0
grep -Fxq 'No tracked Go modules were found' "$tmp/result"
finished=1
