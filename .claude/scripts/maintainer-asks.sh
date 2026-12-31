#!/usr/bin/env bash
# maintainer-asks.sh — check the open maintainer asks, and deliver the urgent ones.
#
# Asks and announcements are issues in this repository labelled maintainer-ask. The maintainer reads
# them there, so nothing repeats them (ADR 0024). An urgent ask also gets him assigned by
# github-actions[bot], because GitHub never notifies a user about their own activity and host agents
# act through his account (monorepo#4305).
#
# Subcommands:
#   check [--repo OWNER/REPO]
#     Report each open ask that lacks one of its four sections, does not start its title with its
#     kind, shows a private-content marker or was filed by an account that may not file one. A finding names the ask and the kind, never the
#     text found. The markers are a backstop for text the agents write, not a guarantee.
#   urgent [--repo OWNER/REPO] [--dry-run]
#     Assign him the unanswered asks labelled maintainer-ask-urgent, at most three per UTC day. Only
#     an ask from the maintainer's own account qualifies.
#
# Exit: 0 done with no finding; 1 a finding, each printed; 2 unknown: a usage error, a failed GitHub
# read or write, or an abort before the end.
set -euo pipefail

tmp="$(mktemp -d)"
maintainer_asks_finished=0
# Bash 3.2 can hand an EXIT trap a zero status for a `set -u` abort, so only `finish` may leave with
# status 0 (cleanup-trap-fail-closed.test.sh).
# shellcheck disable=SC2317,SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local rc=$?
  rm -rf "$tmp"
  if [ "$maintainer_asks_finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "maintainer-asks.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    rc=2
  fi
  exit "$rc"
}
trap on_exit EXIT

# Marks normal completion before exiting, so the EXIT trap preserves the requested status.
finish() {
  maintainer_asks_finished=1
  exit "$1"
}

maintainer=devantler
bot='github-actions[bot]'
ask_label="maintainer-ask"
ask_sections=("Question" "Options" "Recommendation" "If unanswered")

# Private-content markers: what a public ask must never show, in a form a line can match.
# Each kind has its grep flags and an extended regular expression.
private_kinds=(ip-address ipv6-address email-address phone-number money credential armoured-block credential-assignment private-hostname spend-heading spend-wording)
private_flags=(-E -E -E -E -iE -E -iE -iE -iE -iE -iE)
private_patterns=(
  '(^|[^0-9.])([0-9]{1,3}\.){3}[0-9]{1,3}([^0-9]|$)'
  # Eight full groups, or any "::" compressed form: groups on either side of the "::", or none.
  # Times such as 06:17:00 have too few groups and no "::", so they never match.
  '(^|[^0-9A-Za-z:])(([0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}|([0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4}){0,6})?::([0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4}){0,6})?)([^0-9A-Za-z:]|$)'
  '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'
  # Include common eight- and ten-digit national layouts without matching date fragments or
  # longer numeric identifiers. The author still has to leave private detail out.
  '(tel:|\+[0-9]{1,3}[ .-]?[0-9]{2,4}([ .-]?[0-9]{2,4}){2,}|(^|[^0-9A-Za-z])([0-9]{8}|[0-9]{10}|([0-9]{2}[ .-]){3}[0-9]{2}|[0-9]{4}[ .-][0-9]{4}|([0-9]{3}[ .-]|\([0-9]{3}\)[ .-]?)[0-9]{3}[ .-][0-9]{4})([^0-9A-Za-z]|$))'
  '(\$|€|£) ?[0-9]|(^|[^a-z])(kr|dkk|eur|usd|gbp|sek|nok)\.? ?[0-9]|[0-9][0-9.,]* ?(kr|dkk|eur|usd|gbp|sek|nok|kroner|dollars?|euros?)([^a-z]|$)'
  '(^|[^A-Za-z0-9])(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[abprs]-[A-Za-z0-9-]{10,}|sk-[A-Za-z0-9_-]{20,})'
  # Any armoured block (a key, a certificate, a signature), whatever its label: an ask never needs one,
  # so every opening armour line is refused rather than a list of private-key labels (monorepo#4302).
  '-----BEGIN '
  # A secret, token, password or API key written as an assignment, the form agent-telemetry.sh redacts,
  # and an Authorization header or bearer token.
  'authorization["'"'"']?[[:space:]]*[:=]|bearer[[:space:]]+[A-Za-z0-9._~+/=-]{8,}|(secret|token|password|passwd|api[_-]?key)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[^"'"'"'[:space:],}]{8,}'
  '[A-Za-z0-9-]\.(internal|local|localdomain|lan|intranet|corp|home\.arpa|ts\.net|svc)([^A-Za-z0-9-]|$)'
  '^#{1,6}[[:space:]].*(spend|money|costs?|invoice|billing|savings?)'
  # Spend findings never belong in public, so spend wording in ordinary prose is refused too.
  '(^|[^a-z])(spend(ing|s)?|costs?|invoices?|billing|budgets?|expenses?|savings?)([^a-z]|$)'
)

found=0
# Reports a known finding and remembers that the completed command must not report clean.
finding() {
  echo "$*" >&2
  found=1
}

# Prints invalid arguments and exits with the UNKNOWN status through the guarded completion path.
usage() {
  echo "maintainer-asks.sh: $*" >&2
  echo "usage: maintainer-asks.sh check|urgent ... (see the header comment)" >&2
  finish 2
}

# Stops on an unreadable or failed operation without treating it as a clean empty result.
unknown() {
  echo "UNKNOWN: $*" >&2
  finish 2
}

# Requires an option's following argument to exist and contain a value.
need_value() {
  if [ "$#" -lt 2 ] || [ -z "$2" ]; then
    usage "$1 needs a value"
  fi
}

# Accepts only an owner/repository pair before constructing any GitHub API path.
check_repo() {
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage "--repo OWNER/REPO is required (or GITHUB_REPOSITORY)"
}

# The fields each kind of GitHub object must carry before the script decides anything from it,
# declared once (monorepo#4302). Every object read is checked against its kind's whole list, so a
# partial object is UNKNOWN by construction: no decision falls back to a default for a missing field.
# A field is a dotted path and its shape: number, string, text (present, a string or null, as GitHub
# writes an empty body), timestamp (a valid UTC ISO 8601 time) or logins (a list of accounts).
required_ask='{"number":"number","title":"string","user.login":"string","html_url":"string","body":"text","state":"string","labels":"labels","assignees":"logins","created_at":"timestamp"}'
required_comment='{"id":"number","body":"text","user.login":"string"}'
# Only a reply's own unquoted prose can answer an ask. Keep this shared by direct and numbered
# replies; a short closing fence cannot end a longer opening fence.
# shellcheck disable=SC2016 # Constant jq program, not shell expansion.
reply_lines_def='def reply_lines:
  gsub("\\r"; "") | split("\n")
  | reduce .[] as $line ({fence:"", lines:[]};
      ($line | sub("^ {0,3}"; "")) as $trim
      | if .fence == "" and ($trim | test("^(?:`{3,}|~{3,})")) then
          .fence = ($trim | capture("^(?<fence>`{3,}|~{3,})").fence)
        elif .fence != "" then
          .fence as $fence
          | if ($trim | test("^" + $fence[0:1] + "{" + ($fence | length | tostring) + ",}[ \\t]*$"))
            then .fence = "" else . end
        else .lines += [$line] end)
  | .lines[] | select(test("^[^> \\t]"));'
# shellcheck disable=SC2016 # A jq program, not a shell expansion.
conforms_def='def conforms($spec):
  . as $o | type == "object" and all($spec | to_entries[];
    (.key | split(".")) as $p | .value as $shape
    | ($o | getpath($p)) as $v
    | if $shape == "number" then ($v | type) == "number"
      elif $shape == "string" then ($v | type) == "string"
      elif $shape == "text" then ($o | getpath($p[:-1]) | type == "object" and has($p[-1]))
        and (($v | type) == "string" or $v == null)
      elif $shape == "timestamp" then ($v | type) == "string"
        and ((try ($v | fromdateiso8601 | todateiso8601) catch null) == $v)
      elif $shape == "logins" then ($v | type) == "array" and all($v[]; type == "object" and (.login | type) == "string")
      elif $shape == "labels" then ($v | type) == "array" and all($v[]; type == "object" and (.name | type) == "string")
      else false end);'

# Reads every page of an issue listing into $2 as one JSON array, leaving out pull requests. Every
# issue must carry the fields $3 (one of the required_* lists) declares. A failed read, an empty
# response or anything but pages of complete issues is UNKNOWN, never an empty list.
read_issues() {
  local path=$1 out=$2 spec=$3
  gh api --paginate "$path" >"$tmp/page.json" || unknown "could not read $path"
  [ -s "$tmp/page.json" ] || unknown "an empty response for $path"
  jq -s --argjson spec "$spec" "$conforms_def"'
    if all(.[]; type == "array") and all(.[][]; type == "object")
    then [.[][] | select(has("pull_request") | not)]
         | if all(.[]; conforms($spec)) then . else error("an incomplete issue") end
    else error("not a list of issues") end' "$tmp/page.json" >"$out" 2>/dev/null ||
    unknown "an unexpected or incomplete response for $path"
}

# Splits the open asks into those from an account that may file one and the numbers of the others.
# $1 is `urgent` when only the maintainer's own asks qualify, `any` when the two Apps' do too.
fetch_asks() {
  read_issues "repos/$repo/issues?state=open&labels=$ask_label&per_page=100" "$tmp/asks-all.json" "$required_ask"
  jq -e 'all(.[]; .state == "open")' "$tmp/asks-all.json" >/dev/null || unknown "unexpected ask state"
  jq --arg who "$maintainer" --arg mode "$1" '
    def eligible:
      .user.login == $who
      or ($mode == "any" and (.user.login | IN("botantler-1[bot]", "botantler-2[bot]")));
    {eligible: (map(select(eligible)) | sort_by([
        if any(.labels[]; .name == "maintainer-ask-cap-delayed") then 0 else 1 end, .number])),
     refused: (map(select(eligible | not) | .number) | sort)}' \
    "$tmp/asks-all.json" >"$tmp/classified-asks.json" || unknown "could not classify the asks"
  jq '.eligible' "$tmp/classified-asks.json" >"$tmp/asks.json" || unknown "could not read eligible asks"
  jq -r '.refused[]' "$tmp/classified-asks.json" >"$tmp/untrusted.txt" || unknown "could not read refused asks"
}

# Select the maintainer's own replies, excluding disclosed agent output and sender/trigger markers.
# This only suppresses a repeated question; it never executes or grants authority from reply text.
# Strip only the canonical disclosure's quote level; a nested quotation is still quoted material.
human_comments() {
  read_issues "repos/$repo/issues/$1/comments?per_page=100" "$2" "$required_comment"
  jq --arg who "$maintainer" "$reply_lines_def"'
    map(select(.user.login == $who and (.body | type) == "string")
      | select((.body | [reply_lines] | length) > 0)
      | select((.body | gsub("\\r"; "") | split("\n") | map(select(test("\\S"))) | first
        | sub("^[ \\t]*(?:[-*+][ \\t]+)*(?:>[ \\t]*)?(?:[-*+][ \\t]+)*"; "")
        | test("^(?:🤖[ \\t]*)?(?:Generated by the|Generated with \\[|Sent using|@(?:codex|coderabbitai|cursor)\\b)"; "i")) | not))' \
    "$2" >"$2.human" || unknown "could not classify maintainer replies"
}

# Removes the asks he already answered. A direct maintainer reply counts as a response, leaving any
# follow-up decision to the engineer.
filter_answered_asks() {
  local number
  : >"$tmp/answered.txt"
  jq -r '.[].number' "$tmp/asks.json" >"$tmp/ask-numbers.txt"
  while IFS= read -r number; do
    human_comments "$number" "$tmp/ask-comments-$number.json"
    if jq -e 'length > 0' "$tmp/ask-comments-$number.json.human" >/dev/null; then
      printf '%s\n' "$number" >>"$tmp/answered.txt"
    fi
  done <"$tmp/ask-numbers.txt"
  jq --rawfile answered "$tmp/answered.txt" '($answered | split("\n")) as $ids
    | map(select((.number | tostring) as $n | ($ids | index($n)) == null))' \
    "$tmp/asks.json" >"$tmp/unanswered.json" || unknown "could not remove answered asks"
  mv "$tmp/unanswered.json" "$tmp/asks.json"
}

# Prints the text under "### <name>" in the body file $1, up to the next heading, without the blank
# lines around it. An issue form writes "_No response_" for an empty field, which counts as empty.
section_text() {
  awk -v name="$2" '
    { sub(/\r$/, ""); line = $0; sub(/[ \t]+$/, "", line) }
    # Spelled without an interval: an older mawk reads "{1,3}" literally.
    line ~ /^##?#?[ \t]/ {
      if (inside) { inside = 0; done = 1 }
      else if (!done && line == "### " name) { inside = 1; next }
    }
    inside { lines[++n] = $0 }
    END {
      s = 1; while (s <= n && lines[s] ~ /^[ \t]*$/) s++
      e = n; while (e >= s && lines[e] ~ /^[ \t]*$/) e--
      if (s == e && lines[s] ~ /^[ \t]*_No response_[ \t]*$/) e = s - 1
      for (i = s; i <= e; i++) print lines[i]
    }' "$1"
}

# Prints the numbers of the lines in file $3 that match regex $2 with grep flags $1. Returns 1 when no
# line matches and 2 when grep fails. The matched text itself is never printed.
matching_lines() {
  local out rc=0
  # -a reads the file as text, so a stray byte can never turn the line list into "Binary file matches".
  out="$(grep -a -n "$1" -e "$2" -- "$3")" || rc=$?
  case "$rc" in
  0) printf '%s\n' "$out" | cut -d: -f1 ;;
  1) return 1 ;;
  *) return 2 ;;
  esac
}

# Reports every private-content marker in file $1 as "<$2>:<line>: private-content: <kind>". Returns 0
# when there is none, 1 when there is one and 2 when the file cannot be read.
scan_private() {
  local i=0 rc scanned lines line any=0
  cp "$1" "$tmp/scan.txt" || return 2
  # The phone-number check reads a copy without github.com link paths and anchors: a comment or run
  # link carries a long numeric id that fits a national layout (monorepo#5006). Query strings are kept,
  # and every other kind still reads the full text, so an address inside a link is still caught.
  sed -E 's#https?://github\.com/[^][:space:]()<>"'"'"'?]*##g' "$tmp/scan.txt" >"$tmp/scan-phone.txt" || return 2
  while [ "$i" -lt "${#private_kinds[@]}" ]; do
    rc=0 scanned="$tmp/scan.txt"
    [ "${private_kinds[$i]}" = phone-number ] && scanned="$tmp/scan-phone.txt"
    lines="$(matching_lines "${private_flags[$i]}" "${private_patterns[$i]}" "$scanned")" || rc=$?
    case "$rc" in
    0)
      while IFS= read -r line; do
        finding "$2:$line: private-content: ${private_kinds[$i]}"
      done <<<"$lines"
      any=1
      ;;
    1) ;;
    *) return 2 ;;
    esac
    i=$((i + 1))
  done
  return "$any"
}

# Loads ask $1 (an index into the asks) into ask_number, ask_missing and ask_private. Reports each
# missing section and each private-content marker anywhere in the title (line 1) or the body, since
# all of it is public.
load_ask() {
  local name rc
  ask_number="$(jq -r --argjson i "$1" '.[$i].number' "$tmp/asks.json")"
  jq -r --argjson i "$1" '.[$i].body // ""' "$tmp/asks.json" >"$tmp/ask-body.md"
  ask_missing=""
  {
    jq -r --argjson i "$1" '.[$i].title' "$tmp/asks.json"
    cat "$tmp/ask-body.md"
  } >"$tmp/ask-text.md"
  for name in "${ask_sections[@]}"; do
    section_text "$tmp/ask-body.md" "$name" >"$tmp/section.md"
    if [ ! -s "$tmp/section.md" ]; then
      ask_missing="${ask_missing:+$ask_missing, }$name"
      finding "MISSING-SECTION #$ask_number $name"
    fi
  done
  rc=0
  scan_private "$tmp/ask-text.md" "#$ask_number" || rc=$?
  case "$rc" in
  0) ask_private=0 ;;
  1) ask_private=1 ;;
  *) unknown "could not check the text of #$ask_number" ;;
  esac
}

# Checks every open ask without writing anything. The maintainer finds an ask through a view that
# searches for the kind in its title, so an ask without one stays unseen.
cmd_check() {
  local count i number title
  repo="${GITHUB_REPOSITORY:-}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --repo)
      need_value "$@"
      repo=$2
      shift 2
      ;;
    *) usage "unknown check option: $1" ;;
    esac
  done
  check_repo
  fetch_asks any
  count="$(jq 'length' "$tmp/asks.json")" || unknown "could not count the asks"
  i=0
  while [ "$i" -lt "$count" ]; do
    load_ask "$i"
    title="$(jq -r --argjson i "$i" '.[$i].title' "$tmp/asks.json")"
    case "$title" in
    '🙋 Ask: '* | '📤 Share: '* | '📣 Announcement: '*) ;;
    *) finding "MISSING-KIND #$ask_number" ;;
    esac
    i=$((i + 1))
  done
  while IFS= read -r number; do
    [ -z "$number" ] || finding "UNTRUSTED-ASK #$number"
  done <"$tmp/untrusted.txt"
  [ "$found" -eq 1 ] || echo "CLEAN: $count open ask(s) checked"
  finish "$found"
}

# Sweep the whole queue: GitHub replaces pending concurrency runs, so the triggering issue alone is
# not a durable queue.
# Assignment events are the ledger, including closed/relabelled issues and ambiguous retries.
cmd_urgent() {
  local dry=0 number count today unproven=0
  repo="${GITHUB_REPOSITORY:-}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --repo)
      need_value "$@"
      repo=$2
      shift 2
      ;;
    --dry-run)
      dry=1
      shift
      ;;
    *) usage "unknown urgent option: $1" ;;
    esac
  done
  check_repo
  fetch_asks urgent
  filter_answered_asks
  jq -r '.[] | select(any(.labels[]; .name == "maintainer-ask-urgent")) | .number' \
    "$tmp/asks.json" >"$tmp/urgent-numbers.txt"
  if [ ! -s "$tmp/urgent-numbers.txt" ]; then
    echo "NO-URGENT-ASKS"
    finish 0
  fi
  read_issues "repos/$repo/issues/events?per_page=100" "$tmp/events.json" \
    '{"id":"number","event":"string","created_at":"timestamp"}'
  jq -e "$conforms_def"' all(.[] | select(.event == "assigned");
    conforms({"actor.login":"string","assigner.login":"string","assignee.login":"string","issue.number":"number"}))' \
    "$tmp/events.json" >/dev/null || unknown "incomplete assignment history"
  today=$(date -u +%Y-%m-%d)
  # Count all bot assignments conservatively.
  # Removing an urgent label or closing an ask cannot replenish the notification budget.
  jq --arg who "$maintainer" --arg bot "$bot" '
    unique_by(.id)
    | map(select(.event == "assigned" and .assigner.login == $bot and .assignee.login == $who))' \
    "$tmp/events.json" >"$tmp/assignments.json" || unknown "could not classify assignment history"
  count=$(jq --arg day "$today" '[.[] | select(.created_at[0:10] == $day)] | length' "$tmp/assignments.json")
  while IFS= read -r number; do
    # Re-read the actual target and human replies immediately before each write.
    gh api "repos/$repo/issues/$number" >"$tmp/current.json" || unknown "could not refresh urgent #$number"
    jq -e --argjson spec "$required_ask" --argjson n "$number" "$conforms_def"' conforms($spec) and .number == $n and (has("pull_request") | not)' \
      "$tmp/current.json" >/dev/null || unknown "incomplete urgent #$number"
    jq -e '.state == "open" or .state == "closed"' "$tmp/current.json" >/dev/null || unknown "invalid urgent state"
    jq -s --arg who "$maintainer" 'map(select(.state == "open" and .user.login == $who
      and any(.labels[]; .name == "maintainer-ask") and any(.labels[]; .name == "maintainer-ask-urgent")))' \
      "$tmp/current.json" >"$tmp/asks.json"
    filter_answered_asks
    [ "$(jq length "$tmp/asks.json")" -gt 0 ] || continue
    if jq -e --argjson n "$number" 'any(.[]; .issue.number == $n)' "$tmp/assignments.json" >/dev/null; then
      echo "ALREADY-DELIVERED #$number"
      continue
    fi
    if jq -e 'any(.labels[]; .name == "maintainer-ask-delivered")' "$tmp/current.json" >/dev/null; then
      finding "UNPROVEN #$number: delivery marker outside the readable history; never resend it"
      unproven=1
      continue
    fi
    if jq -e --arg who "$maintainer" 'any(.assignees[]; .login == $who)' "$tmp/current.json" >/dev/null; then
      finding "UNPROVEN #$number: assigned without a proven bot delivery; never toggle its assignment"
      unproven=1
      continue
    fi
    if [ "$count" -ge 3 ]; then
      if [ "$dry" -eq 0 ] && ! jq -e 'any(.labels[]; .name == "maintainer-ask-cap-delayed")' "$tmp/current.json" >/dev/null; then
        gh api -X POST "repos/$repo/issues/$number/labels" -f 'labels[]=maintainer-ask-cap-delayed' >/dev/null ||
          unknown "could not mark cap-delayed #$number"
        gh api "repos/$repo/issues/$number" >"$tmp/marked.json" || unknown "could not verify cap delay"
        jq -e --argjson spec "$required_ask" --argjson n "$number" "$conforms_def"' conforms($spec)
          and .number == $n and any(.labels[]; .name == "maintainer-ask-cap-delayed")' "$tmp/marked.json" >/dev/null ||
          unknown "cap delay did not read back"
      fi
      echo "CAP-DELAYED #$number"
      continue
    fi
    load_ask 0
    if [ "$ask_private" -ne 0 ] || [ -n "$ask_missing" ]; then
      unknown "urgent #$number is not public-safe and complete"
    fi
    if [ "$dry" -eq 1 ]; then
      echo "WOULD-ASSIGN #$number"
    else
      gh api -X POST "repos/$repo/issues/$number/assignees" -f "assignees[]=$maintainer" >"$tmp/assigned.json" ||
        unknown "assignment of urgent #$number is ambiguous; retry against the event ledger"
      jq -e --argjson spec "$required_ask" --argjson n "$number" --arg who "$maintainer" "$conforms_def"'
        conforms($spec) and .number == $n and any(.assignees[]; .login == $who)' "$tmp/assigned.json" >/dev/null ||
        unknown "urgent #$number assignment was not confirmed"
      gh api "repos/$repo/issues/$number" >"$tmp/assigned-readback.json" || unknown "could not verify urgent assignment"
      jq -e --argjson spec "$required_ask" --argjson n "$number" --arg who "$maintainer" "$conforms_def"'
        conforms($spec) and .number == $n and any(.assignees[]; .login == $who)' "$tmp/assigned-readback.json" >/dev/null ||
        unknown "urgent assignment did not read back"
      gh api -X POST "repos/$repo/issues/$number/labels" -f 'labels[]=maintainer-ask-delivered' >/dev/null ||
        unknown "urgent #$number delivered but marker failed; retry against the event ledger"
      gh api "repos/$repo/issues/$number" >"$tmp/delivered-readback.json" || unknown "could not verify delivery marker"
      jq -e --argjson spec "$required_ask" --argjson n "$number" "$conforms_def"' conforms($spec)
        and .number == $n and any(.labels[]; .name == "maintainer-ask-delivered")' "$tmp/delivered-readback.json" >/dev/null ||
        unknown "urgent #$number delivered but marker did not read back"
      echo "DELIVERED #$number"
    fi
    count=$((count + 1))
  done <"$tmp/urgent-numbers.txt"
  if [ "$unproven" -ne 0 ]; then
    unknown "some urgent asks have unproven delivery; other eligible asks were processed"
  fi
  finish "$found"
}

[ "$#" -gt 0 ] || usage "a subcommand is required"
subcommand=$1
shift
case "$subcommand" in
check) cmd_check "$@" ;;
urgent) cmd_urgent "$@" ;;
*) usage "unknown subcommand: $subcommand" ;;
esac
