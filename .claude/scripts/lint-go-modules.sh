#!/usr/bin/env bash
# MegaLinter starts from the repository root, which has no Go module (#5443).
# Retain its arguments and run the same linter in every tracked module.
set -euo pipefail

if [[ ${1:-} != run ]]; then
  exec golangci-lint "$@"
fi

workspace=$(git rev-parse --show-toplevel)

lint_modules() {
  local module result
  local status=0 found=0
  while IFS= read -r -d '' module; do
    found=1
    if [[ ! -f "$workspace/$module" ]]; then
      printf 'Cannot read tracked Go module %s\n' "$module" >&2
      status=2
      continue
    fi

    printf 'Linting Go module %s\n' "$module"
    if (
      cd "$workspace/${module%go.mod}" || exit 2
      # Use the module's declared toolchain when it is newer than the image's.
      GOWORK=off GOTOOLCHAIN=auto golangci-lint "$@"
    ); then
      continue
    else
      result=$?
      if ((result > status)); then
        status=$result
      fi
    fi
  done

  if ((found == 0)); then
    printf 'No tracked Go modules were found\n' >&2
    return 2
  fi
  return "$status"
}

git -C "$workspace" ls-files -z --cached -- ':(glob)**/go.mod' |
  lint_modules "$@"
