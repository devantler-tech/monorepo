#!/usr/bin/env bash
# test-inputs: .claude/guides/cadence.md
# Tests for small-go-test.sh. A fake `go` first on PATH stands in for a passing, a failing, a large and
# a slow test, so no case needs Go, a network or real memory use.
set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
impl="${script_dir}/small-go-test.sh"
failures=0
fixture="$(mktemp -d)" || exit 2
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/bin" "$fixture/tmp"

cat >"$fixture/bin/go" <<'GO'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$FIXTURE/args"
printf '%s\n' "$TMPDIR" >"$FIXTURE/folder"
case "$CASE" in
pass) exit 0 ;;
fail) exit 1 ;;
large)
	mkdir -p "$GOCACHE"
	dd if=/dev/zero of="$GOCACHE/object" bs=1048576 count=40 2>/dev/null
	sleep 60 &
	echo $! >"$FIXTURE/child"
	wait
	;;
slow) sleep 60 ;;
esac
GO
printf '#!/usr/bin/env bash\nexit 1\n' >"$fixture/ps-broken"
chmod +x "$fixture/bin/go" "$fixture/ps-broken"

# check <what> <expected exit> <expected text> <case> [VAR=value ...] -- <arguments>
check() {
	local what="$1" want="$2" text="$3" case="$4" got=0
	shift 4
	local settings=()
	while [[ "$1" != -- ]]; do
		settings+=("$1")
		shift
	done
	shift
	env PATH="$fixture/bin:$PATH" TMPDIR="$fixture/tmp/" FIXTURE="$fixture" CASE="$case" \
		${settings[@]+"${settings[@]}"} bash "$impl" "$@" >"$fixture/out" 2>&1 || got=$?
	if [[ "$got" == "$want" ]] && grep -qF -- "$text" "$fixture/out" && [[ -z "$(ls "$fixture/tmp")" ]]; then
		printf '  ok   %s\n' "$what"
	else
		failures=$((failures + 1))
		printf '  FAIL %s: exit %s, left behind: %s\n%s\n' "$what" "$got" "$(ls "$fixture/tmp")" "$(cat "$fixture/out")"
	fi
}

check 'a passing test passes' 0 'go test ended with 0' pass -- -run TestX ./pkg/a
grep -qxF 'test -p 2 -run TestX ./pkg/a' "$fixture/args" || {
	failures=$((failures + 1))
	printf '  FAIL go got other arguments: %s\n' "$(cat "$fixture/args")"
}
if grep -qF '//' "$fixture/folder"; then
	failures=$((failures + 1))
	echo "  FAIL a test gets a folder with two slashes"
fi
check "a failing test keeps go's exit code" 1 'go test ended with 1' fail -- ./pkg/a
check 'a test over the budget is stopped' 3 'over the budget of 20 MiB' large SMALL_GO_TEST_MIB=20 -- ./pkg/a
if kill -0 "$(cat "$fixture/child")" 2>/dev/null; then
	failures=$((failures + 1))
	echo "  FAIL a process of the stopped test still runs"
fi
check 'a test over the time is stopped' 3 'STOPPED after 1 seconds' slow SMALL_GO_TEST_SECONDS=1 -- ./pkg/a
check 'no package is a usage error' 2 'name at least one package' pass --
check 'a budget that is no number is refused' 2 'whole numbers' pass SMALL_GO_TEST_MIB=lots -- ./pkg/a
ln -s "$fixture/ps-broken" "$fixture/bin/ps"
check 'memory that cannot be read is UNKNOWN' 2 'cannot be read' slow -- ./pkg/a

guide="${script_dir}/../guides/cadence.md"
grep -qF 'small-go-test.sh' "$guide" || {
	failures=$((failures + 1))
	echo '  FAIL the cadence guide does not name the script'
}
((failures == 0)) || exit 1
echo 'small-go-test: PASS'
