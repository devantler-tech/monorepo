#!/usr/bin/env bash
#
# small-go-test.sh — run a small `go test` where files and processes share one memory limit
# (monorepo#5394).
#
# In the kagent sandbox the workspace is held in memory. A Go test's downloads, its build cache and its
# processes all count against the worker's limit, and going over it ends the whole run, not only the
# test. One KSail package needs more than a worker has, another needs a fifth of it, and nothing says
# so beforehand. So this script starts the test, adds up what it uses, and stops it at a budget.
#
# Usage, from the module's directory:  bash small-go-test.sh <arguments of go test>
#   small-go-test.sh ./pkg/client/kustomize
#   small-go-test.sh -run TestName ./pkg/client/kustomize
#
# Environment: SMALL_GO_TEST_MIB, the budget in MiB (default 2048), and SMALL_GO_TEST_SECONDS, the time
# limit (default 600).
#
# Exit codes: go test's own; 3 the test went over the budget or the time and was stopped, so leave it to
# CI; 2 it could not run or could not be measured. Neither 2 nor 3 says anything about the code.
set -euo pipefail

unknown() {
	printf 'small-go-test: UNKNOWN: %s\n' "$1" >&2
	exit 2
}

budget="${SMALL_GO_TEST_MIB:-2048}"
limit="${SMALL_GO_TEST_SECONDS:-600}"
[[ "$budget" =~ ^[1-9][0-9]{0,5}$ && "$limit" =~ ^[1-9][0-9]{0,4}$ ]] || unknown 'the budget and the time limit are whole numbers above 0'
(($# > 0)) || unknown 'name at least one package'
command -v go >/dev/null || unknown 'go is not installed'

# Everything the test writes lies in one folder, which goes away with the test.
work="$(mktemp -d "${TMPDIR:-/tmp}/small-go-test.XXXXXX")" || unknown 'no folder for the caches'
work="$(cd "$work" && pwd)" # a TMPDIR ending in a slash would give tests a path with two
group=''
finished=0
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
finish() {
	local rc=$?
	[[ -z "$group" ]] || kill -KILL -- "-$group" 2>/dev/null || true
	chmod -R u+w "$work" 2>/dev/null || true
	rm -rf "$work"
	if ((finished == 0 && rc == 0)); then # Bash 3.2 can report 0 after an unset variable
		printf 'small-go-test: aborted before finishing\n' >&2
		rc=2
	fi
	exit "$rc"
}
trap finish EXIT
trap 'exit 2' HUP INT TERM
mkdir "$work/tmp"

# The files and the resident memory of the test's processes, in MiB.
used() {
	local files processes
	# Files that vanish while du reads are normal here, so only its number counts.
	files="$(du -sk "$work" 2>/dev/null || true)"
	files="${files%%[!0-9]*}"
	processes="$(ps -A -o pgid= -o rss= | awk -v group="$group" '$1 == group { sum += $2 } END { print sum + 0 }')" || return 1
	[[ -n "$files" && -n "$processes" ]] || return 1
	printf '%s\n' "$(((files + processes) / 1024))"
}

set -m # the test gets a process group of its own, so all of it can be stopped
GOCACHE="$work/cache" GOMODCACHE="$work/mod" GOTMPDIR="$work/tmp" TMPDIR="$work/tmp" CGO_ENABLED=0 \
	go test -p 2 "$@" &
group=$!
set +m

peak=0
while kill -0 "$group" 2>/dev/null; do
	now="$(used)" || unknown 'the memory in use cannot be read'
	((now <= peak)) || peak="$now"
	if ((now > budget)); then
		printf 'small-go-test: STOPPED at %s MiB, over the budget of %s MiB. Leave this test to CI.\n' "$now" "$budget" >&2
		exit 3
	fi
	if ((SECONDS > limit)); then
		printf 'small-go-test: STOPPED after %s seconds. Leave this test to CI.\n' "$limit" >&2
		exit 3
	fi
	sleep 1
done
status=0
wait "$group" || status=$?
group=''
printf 'small-go-test: go test ended with %s, about %s MiB at most\n' "$status" "$peak" >&2
finished=1
exit "$status"
