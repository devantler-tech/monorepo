#!/usr/bin/env bash
# test-inputs: .codex/hooks.json .claude/guides/github-artifacts.md .claude/scripts/codex-pr-cli-admission.jq
set -euo pipefail

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
root="$here/../.."
hook="$here/codex-pr-cli-hook.sh"
deny='Use .claude/scripts/open-codex-draft.sh for ordinary Codex drafts. See the GitHub artifacts guide for exceptions.'

# Test the decisive parsed call even on CI hosts without the optional shell parser.
ast=$(jq -nc '
  def literal($word): {Parts:[{Type:"Lit", Value:$word}]};
  def variable($name): {Parts:[{Type:"DblQuoted", Parts:[{Type:"ParamExp", Short:true, Param:{Value:$name}}]}]};
  def assignment($name;$value;$offset):
    {Cmd:{Type:"CallExpr", Assigns:[{Pos:{Offset:$offset}, Name:{Value:$name}, Value:literal($value)}]}};
  {Type:"File", Stmts:[
    assignment("repo";"devantler-tech/platform";0),
    assignment("head";"codex/fixture";35),
    {Cmd:{Type:"IfClause", Cond:[{Cmd:{Type:"CallExpr", Pos:{Offset:75}, Args:[
      literal("gh"),literal("pr"),literal("create"),literal("--draft"),
      literal("--repo"),variable("repo"),literal("--head"),variable("head")
    ]}}]}}
  ]}
')
printf '%s\n' "$ast" | jq -e -f "$here/codex-pr-cli-admission.jq" >/dev/null
nonportfolio=$(jq -c '.Stmts[0].Cmd.Assigns[0].Value.Parts[0].Value = "example-owner/platform"' <<<"$ast")
[[ $(jq -r -f "$here/codex-pr-cli-admission.jq" <<<"$nonportfolio") == false ]]

check() {
  local expected=$1 word=$2 input=$3 result status=0
  result=$(jq -nc --arg command "$input" --arg name "${4:-Bash}" '
    {hook_event_name:"PreToolUse", tool_name:$name, tool_input:{command:$command}}
  ' | bash "$hook" 2>&1) || status=$?
  if [[ "$status" != "$expected" || "$result" != "$word" ]]; then
    printf 'Expected status %s and message %s, got status %s and message %s\n' "$expected" "$word" "$status" "$result" >&2
    exit 1
  fi
}

if command -v shfmt >/dev/null 2>&1; then
  # Build shell input as data so the repository's syntax guard sees the test's
  # syntax rather than nested here-documents inside command substitutions.
  printf -v observed '%s\n' \
    'set -euo pipefail' \
    'repo=devantler-tech/platform' \
    'headbranch=codex/fixture' \
    "cat > note.md <<'BODY'" \
    'Fixture details' \
    'BODY' \
    'if gh pr create --draft --repo "$repo" --base main --head "$headbranch" --title "Fixture" --body-file note.md; then' \
    '  true' \
    'fi'
  check 2 "$deny" "$observed"
  check 2 "$deny" 'rtk proxy gh pr create --draft --repo=github.com/Devantler-Tech/platform --head=codex/example'
  check 2 "$deny" 'rtk gh pr create -d -R devantler-tech/platform -H codex/example'
  check 0 '' 'gh pr create --draft --repo example-owner/platform --head codex/fixture'
  check 0 '' 'gh pr create --draft --repo devantler-tech/platform --head claude/fixture'
  check 0 '' 'gh pr create --draft=false --repo devantler-tech/platform --head codex/fixture'
  check 0 '' 'gh pr create --draft --dry-run --repo devantler-tech/platform --head codex/fixture'
  check 0 '' 'gh pr create --repo devantler-tech/platform --head codex/fixture --title "Discuss --draft"'
  check 0 '' "$observed" 'mcp__other__execute'
  check 0 '' 'bash .claude/scripts/open-codex-draft.sh devantler-tech/platform main codex/fixture "Fixture" note.md'
  check 0 '' 'CODEX_DRAFT_ADMISSION_EXCEPTION=hotfix gh pr create --draft --repo devantler-tech/platform --head codex/fixture'
  check 0 '' 'CODEX_DRAFT_ADMISSION_EXCEPTION=parked-unblocker gh pr create --draft --repo devantler-tech/platform --head codex/fixture'
  check 2 "$deny" 'CODEX_DRAFT_ADMISSION_EXCEPTION=unrecognized gh pr create --draft --repo devantler-tech/platform --head codex/fixture'
  printf -v standalone_exception '%s\n' \
    'CODEX_DRAFT_ADMISSION_EXCEPTION=hotfix' \
    'gh pr create --draft --repo devantler-tech/platform --head codex/fixture'
  check 2 "$deny" "$standalone_exception"
  printf -v quoted_command '%s\n' \
    "cat <<'BODY'" \
    'gh pr create --draft --repo devantler-tech/platform --head codex/fixture' \
    'BODY'
  check 0 '' "$quoted_command"
  printf -v reassigned_repository '%s\n' \
    'repo=devantler-tech/platform' \
    'repo=example-owner/platform' \
    'gh pr create --draft --repo "$repo" --head codex/fixture'
  check 0 '' "$reassigned_repository"
else
  printf '%s\n' 'shfmt unavailable. Verified admission with the parsed Bash fixture.'
fi

jq -e '
  [.hooks.PreToolUse[] as $entry | $entry.hooks[] |
    select(.type == "command" and (.command | endswith("/.claude/scripts/codex-pr-cli-hook.sh\""))) |
    $entry.matcher] == ["^Bash$"]
' "$root/.codex/hooks.json" >/dev/null || {
  printf '%s\n' 'The Codex CLI routing hook is missing or matches other tools.' >&2
  exit 1
}
grep -Fq 'CODEX_DRAFT_ADMISSION_EXCEPTION' "$root/.claude/guides/github-artifacts.md"
printf '%s\n' 'Codex CLI draft routing tests passed.'
