#!/usr/bin/env bash
# Resolve documentation links when the scan checkout omits Agent Plugins (monorepo#5517).
set -euo pipefail

entry=$(git ls-tree --format='%(objectmode) %(objectname)' HEAD -- libraries/agent-plugins)
read -r mode revision <<<"$entry"
if [[ "$mode" != 160000 || ! "$revision" =~ ^[0-9a-f]{40}$ ]]; then
  printf '%s\n' 'Cannot check Agent Plugins links without a pinned submodule commit.' >&2
  exit 2
fi

workspace=$(pwd -P)
workspace_pattern=$(printf '%s' "${workspace// /%20}" | sed 's/[][\\.^$*+?(){}|]/\\&/g')
pattern="^file://$workspace_pattern/libraries/agent-plugins/(.*)"
target="https://github.com/devantler-tech/agent-plugins/blob/$revision/\$1"
exec lychee --remap "$pattern $target" "$@"
