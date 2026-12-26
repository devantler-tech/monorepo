#!/usr/bin/env bash
# Verify that the native checker sees the committed pin and all original arguments.
set -euo pipefail

helper=$(cd "$(dirname "$0")" && pwd -P)/check-pinned-agent-plugin-links.sh
scratch=$(mktemp -d)
finished=0
cleanup() {
  local status=$?
  rm -rf -- "$scratch"
  if [[ "$finished" == 0 && "$status" == 0 ]]; then
    printf '%s\n' 'Link checker fixture aborted before finishing.' >&2
    status=1
  fi
  exit "$status"
}
trap cleanup EXIT

workspace="$scratch/fixture. checkout"
mkdir -p "$workspace" "$scratch/bin"
cat >"$scratch/bin/lychee" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@"
printf '%s\n' "${PATH%%:*}" >"$FIRST_ON_PATH"
exit "${LYCHEE_STATUS:-0}"
STUB
chmod +x "$scratch/bin/lychee"
export PATH="$scratch/bin:$PATH" FIRST_ON_PATH="$scratch/first-on-path"
cd "$workspace"
git init --quiet
git config user.name 'CI Fixture'
git config user.email 'fixture@example.com'
git config core.hooksPath /dev/null
git commit --quiet --no-gpg-sign --allow-empty -m 'test: initialize link fixture'

status=0
output=$(bash "$helper" README.md 2>&1) || status=$?
if [[ "$status" != 2 || "$output" != 'Cannot check Agent Plugins links without a pinned submodule commit.' ]]; then
  printf '%s\n' 'Expected a missing gitlink to fail before calling Lychee.' >&2
  exit 1
fi

pin=0123456789abcdef0123456789abcdef01234567
git update-index --add --cacheinfo "160000,$pin,libraries/agent-plugins"
git commit --quiet --no-gpg-sign -m 'test: pin link targets'
git update-index --cacheinfo '160000,0000000000000000000000000000000000000001,libraries/agent-plugins'

status=0
output=$(LYCHEE_STATUS=2 bash "$helper" --format detailed 'link fixture.md') || status=$?
expected_prefix=$'--remap\n^file://'
expected_path='fixture\.%20checkout/libraries/agent-plugins/(.*)'
expected_target="https://github.com/devantler-tech/agent-plugins/blob/$pin/\$1"
expected_suffix="$expected_path $expected_target"$'\n--format\ndetailed\nlink fixture.md'
if [[ "$status" != 2 || "$output" != "$expected_prefix"*"$expected_suffix" ]]; then
  printf '%s\n' 'Expected Lychee to receive the committed pin and all scan arguments, and keep its failure status.' >&2
  exit 1
fi

if [[ "$(<"$FIRST_ON_PATH")" != /github/runner_temp/tolerate-unavailable-sites ]]; then
  printf '%s\n' 'Expected the shared link checker to come first when it is installed.' >&2
  exit 1
fi

finished=1
