#!/usr/bin/env bash
# test-inputs: **/AGENTS.md **/CLAUDE.md .claude/** .github/workflows/ci.yaml AGENTS.md CLAUDE.md
# test-inputs: .gitmodules docs/**
#
# Guards the layout of this repository's agent instructions: a small always-on AGENTS.md, topic guides
# under .claude/guides/ read on demand, and nested AGENTS.md files next to the code they govern.
#
# Why it needs enforcing: AGENTS.md grew to 495 KB (5,592 lines) because every lesson was appended to
# the one file every session loads. Two concrete costs followed. Codex reads at most 32 KiB of project
# instructions by default (`project_doc_max_bytes`) and silently truncates the rest, so its lanes booted
# with the first 6.6% of the contract — cut off before the trust gate, untrusted-input, egress and git
# safety rules. Claude Code loaded all of it, so every session and every surveyor dispatch paid for
# ~125k tokens of instructions, most of them irrelevant to the task at hand.
#
# Guarded properties:
#   1. the root AGENTS.md stays within its byte budget, and the root plus any nested AGENTS.md stays
#      within Codex's 32 KiB default, so no tool ever reads a truncated contract;
#   2. while the root keeps its CLAUDE.md shim, every nested AGENTS.md has one beside it too — with a
#      root CLAUDE.md present, Claude Code reads CLAUDE.md files only, so a nested AGENTS.md without a
#      shim is invisible to it. (Once #3448 removes the root shim, Claude reads AGENTS.md directly and
#      the nested shims stop being required.);
#   3. the guide index and .claude/guides/ agree exactly (via contract-text.sh), so no guide is
#      orphaned and no indexed guide is missing;
#   4. the sections other tools resolve by name stay in the root: the plugin contract sections, the
#      Stack map the vibe-coding guardrail fails closed without, and the Review guidelines reviewers read;
#   5. every relative link and anchor in the instruction files resolves;
#   6. the scheduled startup, cadence, and review guides fit their reading budgets (#5854).
# Each property has a negative control that must fail for its own reason.

set -euo pipefail

# Set up before the first read, so an early stop anywhere below is reported as a failure.
scratch="$(mktemp -d)"
layout_test_finished=0
cleanup() {
  local rc=$?
  rm -rf "${scratch}"
  if [ "${layout_test_finished}" != 1 ] && [ "${rc}" -eq 0 ]; then
    echo "agent-instructions layout contract: aborted before finishing" >&2
    rc=1
  fi
  exit "${rc}"
}
trap cleanup EXIT

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
contract_text="${repo_root}/.claude/scripts/contract-text.sh"

ROOT_BUDGET_BYTES=29696     # 29 KiB: leaves room under Codex's 32 KiB for a nested AGENTS.md
CODEX_DOC_MAX_BYTES=32768   # Codex `project_doc_max_bytes` default
REQUIRED_HEADROOM_BYTES=500 # Keep a usable editing margin below both limits (#3986).
# Give each split review guide a small editing margin above its current size.
GUIDE_BUDGETS=(
  'kagent-sandbox.md 20000'
  'cadence.md 40000'
  'review-lanes.md 36000'
  'review-requests.md 31000'
  'local-review-round.md 20000'
)
CLAUDE_SHIM=$'# Claude Code instructions\n\n@AGENTS.md'

fail() {
  echo "agent-instructions layout contract: FAIL — $*" >&2
  exit 1
}

check_guide_budget() {
  local root="$1" guide="$2" limit="$3" bytes
  bytes="$(wc -c <"${root}/.claude/guides/${guide}" | tr -d ' ')" || return 1
  if [ "${bytes}" -gt "${limit}" ]; then
    echo "${guide} is ${bytes} B, over its ${limit} B budget"
    return 1
  fi
}

# Discovery completeness governs every role, including workers that read only the core.
core_discovery_rule() {
  local core phrase
  core="$(awk '
    /^### Non-negotiables$/ { inside = 1; next }
    inside && /^#/ { exit }
    inside { for (i = 1; i <= NF; i++) printf "%s ", $i }
  ' "$1")" || return 1
  for phrase in '**Empty discovery.**' 'the same scope without that filter' \
    'failed, incomplete or nonzero control is UNKNOWN' \
    'archived control rows never become portfolio work'; do
    grep -Fq -- "$phrase" <<<"$core" || return 1
  done
}

# Process all headings in one pass per file. Keep the ASCII conversion used by the anchor checks.
anchors() {
  awk '
    /^[[:space:]]*```/ { fence = !fence; next }
    !fence && /^#{1,6} / { sub(/^#+ /, ""); print }
  ' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -E 's/[^a-z0-9 _-]//g; s/ /-/g'
}

link_targets() {
  awk '
    /^[[:space:]]*```/ { fence = !fence; next }
    !fence {
      line = $0
      while (match(line, /\]\([^) ]+\)/)) {
        print substr(line, RSTART + 2, RLENGTH - 3)
        line = substr(line, RSTART + RLENGTH)
      }
    }' "$1"
}

# resolve_rel <dir> <relative-path> — the repository-relative path a link from <dir> points at, with
# `.` and `..` segments applied; fails when the link climbs above the repository root.
resolve_rel() {
  local -a parts=()
  local segment joined
  IFS=/ read -r -a parts <<<"$1"
  [ "$1" = . ] && parts=()
  local -a rel=()
  IFS=/ read -r -a rel <<<"$2"
  for segment in "${rel[@]}"; do
    case "${segment}" in
    '' | .) ;;
    ..)
      [ "${#parts[@]}" -gt 0 ] || return 1
      unset 'parts[${#parts[@]}-1]'
      parts=("${parts[@]+"${parts[@]}"}")
      ;;
    *) parts+=("${segment}") ;;
    esac
  done
  joined="$(
    IFS=/
    printf '%s' "${parts[*]+"${parts[*]}"}"
  )"
  printf '%s' "${joined:-.}"
}

# in_unpopulated_submodule <root> <path> — succeeds when <path> lies inside a submodule that
# <root>/.gitmodules registers and that is not populated here: its files cannot be checked, and the
# submodule owns them. A misspelt submodule name, or a missing file in a populated submodule, fails.
# Returns 1 when <path> is outside every such submodule and 2 when .gitmodules cannot be read.
in_unpopulated_submodule() {
  local root="$1" path="$2" registered key sm status=0
  [ -f "${root}/.gitmodules" ] || return 1
  registered="$(git config --file "${root}/.gitmodules" --get-regexp '^submodule\..*\.path$')" || status=$?
  # git config exits 1 when nothing matches, which only means no submodule is registered.
  [ "${status}" -le 1 ] || return 2
  while read -r key sm; do
    [ -n "${key}" ] && [ -n "${sm}" ] || continue
    case "${path}" in
    "${sm}" | "${sm}"/*)
      [ -e "${root}/${sm}/.git" ] && return 1
      return 0
      ;;
    esac
  done <<<"${registered}"
  return 1
}

# nested_agents <root> — this repository's own nested AGENTS.md files, tracked or new. `git ls-files`
# never descends into a submodule, whose AGENTS.md belongs to that product's repository. A failed
# listing aborts the check rather than reading as "no nested files".
nested_agents() {
  local listing
  listing="$(git -C "$1" ls-files --cached --others --exclude-standard -- ':(glob)**/AGENTS.md')" ||
    {
      echo "cannot list nested AGENTS.md files under $1" >&2
      return 2
    }
  printf '%s\n' "${listing}" | awk '$0 != "AGENTS.md"' | LC_ALL=C sort -u
}

# check_layout <root> — runs every property against a checkout rooted at <root>; prints the first
# violation and returns 1, or returns 0.
check_layout() {
  local root="$1" agents="$1/AGENTS.md" size nested nested_list files file dir
  local targets target path anchor anchor_list chain_size chain_dir submodule_status
  [ -r "${agents}" ] || {
    echo "cannot read ${agents}"
    return 1
  }
  core_discovery_rule "${agents}" ||
    {
      echo "empty-discovery completeness rule is missing from the always-on Non-negotiables core"
      return 1
    }
  nested_list="$(nested_agents "${root}")" || {
    echo "cannot list the nested AGENTS.md files"
    return 1
  }

  # 1. budgets
  size="$(wc -c <"${agents}" | tr -d ' ')"
  [ "${size}" -le "${ROOT_BUDGET_BYTES}" ] ||
    {
      echo "root AGENTS.md is ${size} B, over its ${ROOT_BUDGET_BYTES} B budget —" \
        "move procedures, evidence and edge cases into a guide"
      return 1
    }
  [ "${size}" -le "$((ROOT_BUDGET_BYTES - REQUIRED_HEADROOM_BYTES))" ] ||
    {
      echo "root AGENTS.md leaves less than 500 B headroom below" \
        "its ${ROOT_BUDGET_BYTES} B budget —" \
        "move topic detail into .claude/guides/definition-surfaces.md" \
        "or its owning guide in the AGENTS.md index"
      return 1
    }
  while IFS= read -r nested; do
    [ -n "${nested}" ] || continue
    # Codex concatenates every AGENTS.md from the root down to the working directory, so the budget
    # is the whole chain, not the root plus one file.
    chain_size="${size}"
    chain_dir="$(dirname "${nested}")"
    while [ "${chain_dir}" != . ]; do
      if [ -f "${root}/${chain_dir}/AGENTS.md" ]; then
        chain_size=$((chain_size + $(wc -c <"${root}/${chain_dir}/AGENTS.md" | tr -d ' ')))
      fi
      chain_dir="$(dirname "${chain_dir}")"
    done
    [ "${chain_size}" -le "${CODEX_DOC_MAX_BYTES}" ] ||
      {
        echo "the AGENTS.md chain down to ${nested} is ${chain_size} B," \
          "over Codex's ${CODEX_DOC_MAX_BYTES} B default — Codex would truncate it"
        return 1
      }
    [ "${chain_size}" -le "$((CODEX_DOC_MAX_BYTES - REQUIRED_HEADROOM_BYTES))" ] ||
      {
        echo "the AGENTS.md chain down to ${nested} leaves less than 500 B headroom" \
          "below Codex's ${CODEX_DOC_MAX_BYTES} B limit —" \
          "move topic detail into .claude/guides/tool-call-discipline.md" \
          "or its owning guide in the AGENTS.md index"
        return 1
      }
    # 2. Claude shim beside every nested AGENTS.md
    if [ -e "${root}/CLAUDE.md" ]; then
      [ "$(cat "${root}/$(dirname "${nested}")/CLAUDE.md" 2>/dev/null)" = "${CLAUDE_SHIM}" ] ||
        {
          echo "${nested} has no CLAUDE.md shim containing only its heading and AGENTS.md import"
          return 1
        }
    fi
  done <<<"${nested_list}"
  if [ -e "${root}/CLAUDE.md" ]; then
    [ "$(cat "${root}/CLAUDE.md")" = "${CLAUDE_SHIM}" ] ||
      {
        echo "root CLAUDE.md must contain only its heading and AGENTS.md import"
        return 1
      }
  fi

  # 3. index ↔ guides
  files="$("${contract_text}" --files --root "${root}" 2>&1)" || {
    echo "${files}"
    return 1
  }
  local budget guide limit
  for budget in "${GUIDE_BUDGETS[@]}"; do
    read -r guide limit <<<"${budget}"
    check_guide_budget "${root}" "${guide}" "${limit}" || return 1
  done
  # The assembled text is what the multi-guide contract tests read, so it must be exactly the root
  # followed by each indexed guide — a helper that silently dropped a guide would pass every presence
  # check that happens to be satisfied elsewhere.
  local expected actual listed
  expected="$(
    cat "${agents}"
    while IFS= read -r listed; do
      [ "${listed}" = AGENTS.md ] && continue
      printf '\n'
      cat "${root}/${listed}"
    done <<<"${files}"
  )"
  actual="$("${contract_text}" --root "${root}")" || {
    echo "contract-text.sh failed to print the contract"
    return 1
  }
  [ "${actual}" = "${expected}" ] ||
    {
      echo "contract-text.sh does not print exactly AGENTS.md followed by every indexed guide"
      return 1
    }

  # 4. sections resolved by name must stay in the root
  local heading
  for heading in '## Portfolio map' '## Stack map' '### Agentic engineering plugin contract' \
    '### Trust gate' '### Cadence & focus' '### Durable memory' '### Maintainer channels' \
    '### Spend contract' '### Agent definition locations' '### Authority model' '## Agent guides' \
    '## Review guidelines'; do
    grep -q "^${heading}" "${agents}" ||
      {
        echo "root AGENTS.md lost its '${heading}' section, which another tool resolves by name"
        return 1
      }
  done
  # 5. links and anchors in every instruction file
  while IFS= read -r file; do
    [ -n "${file}" ] || continue
    dir="$(dirname "${file}")" || return 1
    targets="$(link_targets "${root}/${file}")" || {
      echo "cannot read links in ${file}"
      return 1
    }
    while IFS= read -r target; do
      [ -n "${target}" ] || continue
      case "${target}" in
      http://* | https://* | mailto:* | …) continue ;;
      esac
      path="${target%%#*}"
      anchor=""
      [ "${target}" != "${path}" ] && anchor="${target#*#}"
      if [ -z "${path}" ]; then
        path="${file}"
      else
        path="$(resolve_rel "${dir}" "${path}")" ||
          {
            echo "${file} links to ${target}, which leaves the repository"
            return 1
          }
      fi
      # A link into an unpopulated submodule cannot be checked here; the submodule owns that file.
      if [ ! -e "${root}/${path}" ]; then
        submodule_status=0
        in_unpopulated_submodule "${root}" "${path}" || submodule_status=$?
        case "${submodule_status}" in
        0) continue ;;
        2)
          echo "cannot read ${root}/.gitmodules to tell which link targets live in submodules"
          return 1
          ;;
        esac
        echo "${file} links to ${target}, which does not exist"
        return 1
      fi
      path="${root}/${path}"
      if [ -n "${anchor}" ]; then
        # Captured first: piping into `grep -q` under pipefail fails whenever grep exits early.
        anchor_list="$(anchors "${path}")" || {
          echo "cannot read headings in ${path}"
          return 1
        }
        grep -Fxq -- "${anchor}" <<<"${anchor_list}" ||
          {
            echo "${file} links to ${target}, but that file has no such heading"
            return 1
          }
      fi
    done <<<"${targets}"
  done <<<"$(printf '%s\n%s\n' "${files}" "${nested_list}")"

  return 0
}

[ -x "${contract_text}" ] || fail "cannot execute ${contract_text}"
result="$(check_layout "${repo_root}")" || fail "${result}"
echo "ok   the live instruction layout satisfies every property"

# Build the inputs once (#5396). Every control gets a separate copy and a fresh Git repository.
prepare_fixture() {
  local template="${scratch}/template" f
  mkdir -p "${template}/.claude/scripts" "${template}/docs"
  # .gitmodules distinguishes a missing target from a link into an unpopulated submodule.
  cp "${repo_root}/AGENTS.md" "${repo_root}/CLAUDE.md" "${repo_root}/.gitmodules" "${template}/"
  cp -R "${repo_root}/.claude/guides" "${template}/.claude/guides"
  cp "${repo_root}/.claude/scripts/AGENTS.md" "${repo_root}/.claude/scripts/CLAUDE.md" "${template}/.claude/scripts/"
  cp "${repo_root}/docs/AGENTS.md" "${repo_root}/docs/CLAUDE.md" "${template}/docs/"
  # Copy tracked link targets from the working tree, including edits that have not been staged.
  git -C "${repo_root}" ls-files -z -- .claude docs/README.md docs/adr |
    while IFS= read -r -d '' f; do
      [ -e "${template}/${f}" ] && continue
      mkdir -p "${template}/${f%/*}"
      cp "${repo_root}/${f}" "${template}/${f}"
    done
}

fixture() {
  rm -rf "${scratch}/repo"
  cp -R "${scratch}/template" "${scratch}/repo"
  git -C "${scratch}/repo" init -q
}

expect_failure() { # <label> <expected substring>
  local out
  if out="$(check_layout "${scratch}/repo")"; then
    fail "negative control '$1' passed — the property it mutates is unguarded"
  fi
  case "${out}" in
  *"$2"*) echo "ok   negative control: $1" ;;
  *) fail "negative control '$1' failed for the wrong reason: ${out}" ;;
  esac
}

prepare_fixture
fixture
check_layout "${scratch}/repo" >/dev/null ||
  fail "the original fixture does not pass — the controls below would prove nothing"

# Leave a working margin before either hard ceiling (#3986). A root already past a
# target is left intact so this control also catches the original near-limit layout.
pad_fixture_to() {
  local file="$1" target="$2" bytes
  bytes="$(wc -c <"$file" | tr -d ' ')"
  if [ "$bytes" -lt "$target" ]; then
    head -c "$((target - bytes))" /dev/zero | tr '\0' 'x' >>"$file"
  fi
}

# Restore each guide before trying the next limit, so an earlier failure cannot mask a later one.
for budget in "${GUIDE_BUDGETS[@]}"; do
  read -r guide limit <<<"${budget}"
  guide_path=".claude/guides/${guide}"
  pad_fixture_to "${scratch}/repo/${guide_path}" "$((limit + 1))"
  expect_failure "${guide} over budget" "${guide} is $((limit + 1)) B, over its ${limit} B budget"
  cp "${scratch}/template/${guide_path}" "${scratch}/repo/${guide_path}"
done

fixture
pad_fixture_to "${scratch}/repo/AGENTS.md" "$((ROOT_BUDGET_BYTES - 499))"
expect_failure "root with only 499 bytes spare" "less than 500 B headroom"

fixture
pad_fixture_to "${scratch}/repo/AGENTS.md" "$((ROOT_BUDGET_BYTES - 500))"
# Isolate the root boundary from the separate nested-chain ceiling, retaining
# every nested heading so the fixture's instruction links still resolve.
for nested in .claude/scripts/AGENTS.md docs/AGENTS.md; do
  sed -n '/^#/p' "${scratch}/repo/${nested}" >"${scratch}/headings"
  mv "${scratch}/headings" "${scratch}/repo/${nested}"
done
check_layout "${scratch}/repo" >/dev/null ||
  fail "a root retaining exactly 500 bytes of headroom was rejected"
echo "ok   positive control: root exactly 500 bytes of headroom"

fixture
fixture_root_size="$(wc -c <"${scratch}/repo/AGENTS.md" | tr -d ' ')"
pad_fixture_to "${scratch}/repo/.claude/scripts/AGENTS.md" "$((CODEX_DOC_MAX_BYTES - 499 - fixture_root_size))"
expect_failure "nested chain with only 499 bytes spare" "less than 500 B headroom"

fixture
fixture_root_size="$(wc -c <"${scratch}/repo/AGENTS.md" | tr -d ' ')"
pad_fixture_to "${scratch}/repo/.claude/scripts/AGENTS.md" "$((CODEX_DOC_MAX_BYTES - 500 - fixture_root_size))"
check_layout "${scratch}/repo" >/dev/null ||
  fail "a chain retaining exactly 500 bytes of headroom was rejected"
echo "ok   positive control: exactly 500 bytes of chain headroom"

fixture
mkdir -p "${scratch}/repo/.claude/scripts/deep"
printf '# Deep instructions\n' >"${scratch}/repo/.claude/scripts/deep/AGENTS.md"
printf '%s\n' "${CLAUDE_SHIM}" >"${scratch}/repo/.claude/scripts/deep/CLAUDE.md"
fixture_parent_size="$(($(wc -c <"${scratch}/repo/AGENTS.md") + $(wc -c <"${scratch}/repo/.claude/scripts/AGENTS.md")))"
pad_fixture_to "${scratch}/repo/.claude/scripts/deep/AGENTS.md" "$((CODEX_DOC_MAX_BYTES - 499 - fixture_parent_size))"
expect_failure "three-level chain with only 499 bytes spare" "less than 500 B headroom"

fixture
head -c "$((ROOT_BUDGET_BYTES + 1))" /dev/zero | tr '\0' 'x' >>"${scratch}/repo/AGENTS.md"
expect_failure "root over budget" "over its ${ROOT_BUDGET_BYTES} B budget"

fixture
head -c 8000 /dev/zero | tr '\0' 'x' >>"${scratch}/repo/docs/AGENTS.md"
expect_failure "AGENTS.md chain over Codex's limit" "Codex would truncate it"

fixture
rm "${scratch}/repo/docs/CLAUDE.md"
expect_failure "nested AGENTS.md without a Claude shim" "no CLAUDE.md shim"

fixture
printf '\nAdditional instructions\n' >>"${scratch}/repo/CLAUDE.md"
expect_failure "root Claude shim contains instructions" "must contain only its heading and AGENTS.md import"

# Positive control for the shim rule: once the root shim is gone (#3448), Claude reads AGENTS.md
# directly, so nested files no longer need one and the layout must still pass.
fixture
rm "${scratch}/repo/CLAUDE.md" "${scratch}/repo/docs/CLAUDE.md" "${scratch}/repo/.claude/scripts/CLAUDE.md"
check_layout "${scratch}/repo" >/dev/null ||
  fail "a layout with no CLAUDE.md shims at all was rejected — the shim rule must follow the root"
echo "ok   positive control: no root shim, no nested shims required"

fixture
printf '# Orphan\n' >"${scratch}/repo/.claude/guides/orphan.md"
expect_failure "guide missing from the index" "not in the AGENTS.md index"

fixture
rm "${scratch}/repo/.claude/guides/cadence.md"
expect_failure "indexed guide missing" "indexed guide is missing"

fixture
: >"${scratch}/repo/.claude/guides/work-selection.md"
expect_failure "empty indexed guide" "indexed guide is empty"

fixture
# A helper that lists every guide but prints only the root as text: the multi-guide contract tests
# would then read an incomplete contract, so the equality check must refuse it.
cat >"${scratch}/contract-text-stub.sh" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --files ]; then exec "${REAL_CONTRACT_TEXT}" "$@"; fi
while [ $# -gt 0 ]; do
  if [ "$1" = --root ]; then cat "$2/AGENTS.md"; exit 0; fi
  shift
done
STUB
chmod +x "${scratch}/contract-text-stub.sh"
real_contract_text="${contract_text}"
export REAL_CONTRACT_TEXT="${real_contract_text}"
contract_text="${scratch}/contract-text-stub.sh"
expect_failure "contract-text.sh drops guides from its text" "does not print exactly"
contract_text="${real_contract_text}"

fixture
printf '\nSee [nowhere](no-such-file.md).\n' >>"${scratch}/repo/.claude/guides/cadence.md"
expect_failure "dead relative link" "which does not exist"
if link_targets "${scratch}/missing.md" 2>/dev/null; then
  fail "a failed link scan read as an empty list"
fi
echo "ok   negative control: link scan rejects a missing file"

fixture
printf '\nSee [the ladder](../../AGENTS.md#no-such-heading).\n' >>"${scratch}/repo/.claude/guides/cadence.md"
expect_failure "dead anchor" "has no such heading"
if anchors "${scratch}/missing.md" 2>/dev/null; then
  fail "a failed heading scan read as an empty list"
fi
echo "ok   negative control: heading scan rejects a missing file"

# Only a registered, unpopulated submodule excuses a missing target: not a misspelt submodule name
# under a submodule directory, and not a missing file in a populated submodule.
fixture
printf '\nSee [a misspelt submodule](../../infrastructure/fleet-git-ops/AGENTS.md).\n' \
  >>"${scratch}/repo/.claude/guides/cadence.md"
expect_failure "link into an unregistered submodule path" "which does not exist"

fixture
mkdir -p "${scratch}/repo/infrastructure/aws"
printf 'gitdir: ../../.git/modules/aws\n' >"${scratch}/repo/infrastructure/aws/.git"
printf '\nSee [a missing file](../../infrastructure/aws/NO-SUCH-FILE.md).\n' \
  >>"${scratch}/repo/.claude/guides/cadence.md"
expect_failure "missing file in a populated submodule" "which does not exist"

fixture
sed -i.bak 's/^## Stack map$/## Stack catalogue/' "${scratch}/repo/AGENTS.md"
expect_failure "named section moved out of the root" "'## Stack map'"

fixture
awk '
  /^- \*\*Empty discovery\.\*\*/ { skip = 1; next }
  skip && /^  / { next }
  { skip = 0; print }
' "${scratch}/repo/AGENTS.md" >"${scratch}/without-discovery.md"
mv "${scratch}/without-discovery.md" "${scratch}/repo/AGENTS.md"
printf '\n%s %s %s\n' \
  '**Empty discovery.** Confirm the same scope without that filter;' \
  'a failed, incomplete or nonzero control is UNKNOWN;' \
  'archived control rows never become portfolio work.' >>"${scratch}/repo/.claude/guides/work-selection.md"
expect_failure "discovery rule reachable only through a guide" "always-on Non-negotiables core"

fixture
sed -i.bak 's/^### Non-negotiables$/### General rules/' "${scratch}/repo/AGENTS.md"
expect_failure "discovery core section missing" "always-on Non-negotiables core"

layout_test_finished=1
echo "agent-instructions layout contract: PASS"
