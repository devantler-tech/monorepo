#!/usr/bin/env bash
# review-lane-health.sh — is each review lane serving ANYWHERE in the portfolio?
#
# The survey reports review state per pull request, so a lane that is down everywhere looks like many
# pull requests that each simply have no review yet. Cursor Bugbot hit its usage limit on 2026-07-21
# and nothing reported it for weeks while drafts parked on it (monorepo#2561). This check computes one
# verdict per lane from the newest artifacts across recently updated pull requests.
#
# It reads only what the lanes publish on GitHub: CodeRabbit and Codex comments and reviews, the
# Cursor Bugbot check-run at each head, and cursor[bot] comments. Each artifact becomes one event:
#   ok        a completed review (with or without findings)
#   fail      a refusal: rate-limit (states a retry window, clears on its own), usage-limit (only an
#             account admin can lift it), or error (a run that did not happen, e.g. Bugbot neutral+Error)
#   declined  CodeRabbit refused a disclosed request as context rather than an instruction. A learning
#             it stored on ONE pull request causes this (monorepo#3124), so it never moves the lane
#             verdict; its fourth field names that pull request.
#
# Verdict per lane, from its newest events:
#   OK           the newest event is a completed review
#   LIMITED      the newest event is a rate-limit or error refusal and the lane served within --stale-hours;
#                `until=<UTC>` ends the line when that refusal stated its retry window (`elapsed`
#                follows once --now has passed it). Do not request the lane before it (monorepo#3007).
#   DOWN         the newest event is a usage-limit refusal (MAINTAINER-ONLY), or a refusal/error with
#                no completed review within --stale-hours
#   NO-EVIDENCE  no artifact from this lane in the window (not requested; says nothing about health)
#
# Then one CR-DECLINED line per pull request where CodeRabbit declined a disclosed request. The lane is
# serving elsewhere, so this is neither an outage nor a rate limit: record that pull request's no-gate
# and advance it to the next lane. Only the maintainer can remove the learning (CodeRabbit app,
# Learnings). Without this line every run rediscovers the refusal by spending a request there.
#
# DETECTION ONLY. First verify current applicable unavailability, then stop requesting a DOWN lane
# and escalate a maintainer-only limit. Labels are discovery aids, never fallback evidence on their own. Freshly
# verify the underlying authenticated provider evidence, scope and reset/recovery condition. The
# Local review round still requires direct current-PR reads for all verdicts and findings; verified
# applicable unavailability across all three lanes permits immediate fallback without quota waits.
#
# ONE SWEEP IS SHARED. Every lane and interactive session draws on one hourly GitHub budget, and all of
# them run this dozens of times a day (monorepo#3973). The verdict is org-wide and coarse in time, so a
# completed sweep is kept in a private per-user cache and reused for --cache-seconds (default 900).
# Only a COMPLETE sweep is stored. A cache that is missing, too old, from the future, not this user's
# own regular file, for other arguments, or malformed in any line is ignored and a new sweep runs, so
# a failed read still reports UNKNOWN and a stored sweep is never reported past its lifetime.
# A reused sweep is announced on stderr; --refresh forces a new one.
#
# A NEW SWEEP ASKS IN BATCHES. One GraphQL query reads ten pull requests with everything needed from
# each, so a sweep is about 6 queries (6 points) and one search. It used to be four REST reads per pull
# request, of which a busy day charged a median of 79 per sweep (monorepo#4055). stderr states what a
# sweep spent.
#
# Usage:
#   review-lane-health.sh [--org ORG] [--since YYYY-MM-DD] [--limit N] [--stale-hours N] [--now EPOCH]
#                         [--cache-seconds N] [--cache-dir DIR] [--refresh]
#   review-lane-health.sh --events FILE [--stale-hours N] [--now EPOCH]   # classify recorded events
#
# Events are tab-separated: lane (cr|codex|bugbot), ISO-8601 UTC time, ok|fail|declined, cause (- when
# ok; <repo>#<number> when declined), and optionally the ISO-8601 UTC end of a refusal's stated retry
# window (- or absent when it stated none).
#
# Exit 0  no lane is DOWN (a CR-DECLINED line never changes the exit status)
#      1  at least one lane is DOWN
#      2  UNKNOWN — usage error, or a GitHub read failed (a partial sweep is never reported as healthy)
set -euo pipefail

org="devantler-tech" since="" limit=60 stale_hours=72 now="" events_file=""
cache_seconds=900 cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/review-lane-health" refresh=0
usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 2
}
while [ $# -gt 0 ]; do
  case "$1" in
  --org)
    org="${2:-}"
    shift 2 || usage
    ;;
  --since)
    since="${2:-}"
    shift 2 || usage
    ;;
  --limit)
    limit="${2:-}"
    shift 2 || usage
    ;;
  --stale-hours)
    stale_hours="${2:-}"
    shift 2 || usage
    ;;
  --now)
    now="${2:-}"
    shift 2 || usage
    ;;
  --events)
    events_file="${2:-}"
    shift 2 || usage
    ;;
  --cache-seconds)
    cache_seconds="${2:-}"
    shift 2 || usage
    ;;
  --cache-dir)
    cache_dir="${2:-}"
    shift 2 || usage
    ;;
  --refresh)
    refresh=1
    shift
    ;;
  *) usage ;;
  esac
done
[[ "$limit" =~ ^[0-9]+$ && "$stale_hours" =~ ^[0-9]+$ && "$cache_seconds" =~ ^[0-9]+$ ]] || usage
[ -n "$cache_dir" ] || usage
[ -z "$now" ] && now="$(date -u +%s)"
[[ "$now" =~ ^[0-9]+$ ]] || usage
command -v jq >/dev/null || {
  echo "review-lane-health: jq is required — UNKNOWN" >&2
  exit 2
}

tmp="$(mktemp -d)"
# Bash 3.2 reports a `set -u` abort to an EXIT trap as status 0, and the trap's own successful
# cleanup then becomes the script's status. Completion is recorded explicitly, so reaching the end is
# the only way a zero status leaves this script; an abort reports UNKNOWN (monorepo#3414).
review_lane_health_finished=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
review_lane_health_cleanup() {
  local rc=$?
  rm -rf "$tmp"
  if [ "$review_lane_health_finished" != 1 ] && [ "$rc" -ne 2 ]; then
    echo "review-lane-health: aborted before finishing; reporting UNKNOWN rather than a clean pass" >&2
    rc=2
  fi
  exit "$rc"
}
trap review_lane_health_cleanup EXIT
trap 'exit 2' HUP INT TERM

unknown() {
  echo "review-lane-health: UNKNOWN — $*" >&2
  exit 2
}

queries=0 points=0

# read_batch <rows> — read one batch of pull requests in one query. Appends every comment, review and
# Cursor Bugbot run it holds to $tmp/items, and a row with the next cursors to $tmp/next for each pull
# request with more to read. An answer that leaves out any part of what was asked is UNKNOWN.
read_batch() {
  local names cost
  names="$(jq -r '"\(.repo)#\(.number)"' "$1" | tr '\n' ' ')" || unknown "cannot name the pull requests"
  jq -rs --arg org "$org" 'def after: if . == null then "" else ", after: \(@json)" end;
    "query { rateLimit { cost }",
    (to_entries[] | .key as $i | .value |
      "p\($i): repository(owner: \($org | @json), name: \(.repo | @json)) { pullRequest(number: \(.number)) { number",
      "comments(first: 100\(.comments | after)) { pageInfo { hasNextPage endCursor }",
      "  nodes { author { __typename login } updatedAt body } }",
      "reviews(first: 100\(.reviews | after)) { pageInfo { hasNextPage endCursor }",
      "  nodes { author { __typename login } submittedAt body } }",
      "commits(last: 1) { nodes { commit { checkSuites(first: 10, filterBy: {checkName: \"Cursor Bugbot\"}) {",
      "  pageInfo { hasNextPage } nodes { app { slug }",
      "    checkRuns(first: 10, filterBy: {checkName: \"Cursor Bugbot\", checkType: LATEST}) {",
      "      pageInfo { hasNextPage } nodes { completedAt conclusion title } } } } } } } } }"),
    "}"' "$1" >"$tmp/query" || unknown "cannot build the query for ${names% }"
  # gh exits non-zero when the answer carries any error, also beside partial data.
  gh api graphql -F query=@"$tmp/query" </dev/null >"$tmp/reply" || unknown "cannot read ${names% }"
  # GraphQL names an app account without the "[bot]" that REST and the classification below use.
  # `input` fails on an empty answer; a plain filter would accept it as a pass.
  jq -cn --slurpfile rows "$1" 'def login: if .__typename == "Bot" then .login + "[bot]" else .login end;
    def list: if (.nodes | type) == "array" and (.pageInfo.hasNextPage | type) == "boolean"
      then . else error("incomplete list") end;
    def whole: list | if .pageInfo.hasNextPage then error("cut-off list") else .nodes[] end;
    def more: list.pageInfo | if .hasNextPage and .endCursor == null then error("no cursor") else .hasNextPage end;
    input.data as $d | range($rows | length) as $i | $rows[$i] as $row | $d["p\($i)"].pullRequest as $p
    | if $p.number != $row.number then error("missing pull request")
      elif ($p.commits.nodes | type) != "array" then error("missing commits") else "\($row.repo)#\($row.number)" as $pr |
        ($p.comments | list.nodes[] | {pr: $pr, kind: "comment", login: (.author | login), at: .updatedAt, body}),
        ($p.reviews | list.nodes[] | {pr: $pr, kind: "review", login: (.author | login), at: .submittedAt, body}),
        # Later pages carry the same runs again.
        (select($row.comments == null and $row.reviews == null)
          | $p.commits.nodes[].commit.checkSuites | whole | .app.slug as $app | .checkRuns | whole
          | {pr: $pr, kind: "check", app: $app, at: .completedAt, conclusion, title}),
        # A finished list answers with no cursor: keep its last one, so it is not read again.
        (if ($p.comments | more) or ($p.reviews | more) then {kind: "next", row: ($row
          + {comments: ($p.comments.pageInfo.endCursor // $row.comments),
             reviews: ($p.reviews.pageInfo.endCursor // $row.reviews)})} else empty end)
      end' "$tmp/reply" >"$tmp/batch-items" || unknown "incomplete answer for ${names% }"
  jq -c 'select(.kind == "next") | .row' "$tmp/batch-items" >>"$tmp/next" || unknown "cannot read the next pages"
  jq -c 'select(.kind != "next")' "$tmp/batch-items" >>"$tmp/items" || unknown "cannot keep the answer"
  cost="$(jq -r '.data.rateLimit.cost // 0' "$tmp/reply")" || unknown "cannot read the query cost"
  queries=$((queries + 1)) points=$((points + cost))
}

# collect_prs — read every pull request in $tmp/prs to the end of its lists, then append the lane
# events to $tmp/events. One batch holds ten: GitHub answers that well inside its query time limit.
collect_prs() {
  local round=0 from rows
  : >"$tmp/items"
  jq -cR 'split(" ") | {repo: .[0], number: (.[1] | tonumber), comments: null, reviews: null}' \
    "$tmp/prs" >"$tmp/todo" || unknown "cannot read the pull request list"
  rows="$(wc -l <"$tmp/todo" | tr -d ' ')"
  while [ -s "$tmp/todo" ]; do
    round=$((round + 1)) from=1
    # 10,000 items: something is wrong, and a cut-off list is no pass.
    [ "$round" -le 100 ] || unknown "a comment or review list did not end after 100 pages"
    : >"$tmp/next"
    while :; do
      sed -n "$from,$((from + 9))p" "$tmp/todo" >"$tmp/batch" || unknown "cannot split the pull request list"
      [ -s "$tmp/batch" ] || break
      read_batch "$tmp/batch"
      from=$((from + 10))
    done
    mv "$tmp/next" "$tmp/todo"
  done
  jq -r -f "$tmp/classify.jq" "$tmp/items" >>"$tmp/events" || unknown "cannot classify the artifacts"
  echo "review-lane-health: read $rows pull requests in $queries GraphQL queries ($points points)" >&2
}

# One jq program classifies comments, review objects and Bugbot runs. Each lane counts only its own bot
# and only exact artifact shapes, so a review that merely discusses a rate or usage limit is never a
# refusal.
# CodeRabbit's auto-generated summary is not evidence: a refusal refreshes it.
cat >"$tmp/classify.jq" <<'JQ'
def body: .body // "";
def text: body | gsub("^(\\s*<!--[\\s\\S]*?-->)*\\s*"; "");
def invocation: body | contains("<!-- CodeRabbit review command invocation");
# A review whose findings all sit outside the diff opens with this block instead of the marker.
# CodeRabbit has since reworded its opening twice ("## Actionable comments" from 2026-12-05,
# "**N actionable comments inline**" and "### Outside the diff (N)" from 2026-12-13), and no review
# matched these openings any more. Every one carries the hidden review-status marker, so a review object
# with that marker counts whatever its opening says. The caller applies this to review objects only,
# so the marker in a comment never counts.
def review_body: (text | startswith("**Actionable comments posted:")
    or startswith("> [!CAUTION]\n> Some comments are outside the diff"))
  or (body | contains("<!-- This is an auto-generated comment by CodeRabbit for review status -->"));
# The refusal's own retry window ("Next included review available in 51 minutes", "available in:
# 16 minutes", "available in **1 hour and 5 minutes**", "available in 40 seconds") as the UTC time
# it ends; - when it states none. Whole-minute waits are rounded down by the provider,
# so reserve one more minute unless seconds were stated explicitly (monorepo#4101).
def retry_until:
  ([body | capture("available in:?[*\\s]*(?:(?<h>[0-9]+)\\s*hours?[,\\s]*(?:and\\s*)?)?(?:(?<m>[0-9]+)\\s*minutes?[,\\s]*(?:and\\s*)?)?(?:(?<s>[0-9]+)\\s*seconds?)?"; "i")]
    | map(select(.h != null or .m != null or .s != null)) | first) as $w
  | if $w == null then "-"
    else (.at | fromdateiso8601) + (($w.h // "0" | tonumber) * 3600) + (($w.m // "0" | tonumber) * 60)
      + ($w.s // "0" | tonumber)
      + (if $w.s == null then 60 else 0 end)
      | todateiso8601 end;
select(.at != null) |
if .kind == "check" then
  # Only the Cursor app's run, and only the three documented conclusion/title pairs, count.
  if .app != "cursor" then empty
  elif (.conclusion == "SUCCESS" or .conclusion == "NEUTRAL") and .title == "Bugbot Review"
  then "bugbot\t\(.at)\tok\t-"
  elif .conclusion == "NEUTRAL" and .title == "Error" then "bugbot\t\(.at)\tfail\terror"
  else empty end
elif .login == "coderabbitai[bot]" then
  if (body | contains("<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->"))
    or (invocation and (body | contains("Review rate limited")))
  then "cr\t\(.at)\tfail\trate-limit\t\(retry_until)"
  # A chat reply (never a review or command reply) that calls a disclosed request context and says it
  # started nothing. The wording varies per reply, so both halves are matched loosely but required.
  elif .kind == "comment" and (invocation | not)
    and (body | contains("<!-- This is an auto-generated reply by CodeRabbit -->"))
    and (body | test("disclosed[^\n]*\\bcontext\\b"; "i"))
    and (body | test("did not (start|trigger)|does not authorize|not a maintainer instruction|maintainer-authenticated"; "i"))
  then "cr\t\(.at)\tdeclined\t\(.pr)"
  elif (.kind == "review" and review_body)
    or (invocation and (body | test("Full review is complete for [0-9a-f]{7,40}|Reviewed pull request .* at `?[0-9a-f]{7,40}")))
  then "cr\t\(.at)\tok\t-"
  else empty end
elif .login == "chatgpt-codex-connector[bot]" then
  if .kind == "review" then "codex\t\(.at)\tok\t-"
  elif body | test("## Review finding|Didn't find any major issues") then "codex\t\(.at)\tok\t-"
  elif body | contains("You have reached your Codex usage limits") then "codex\t\(.at)\tfail\tusage-limit"
  else empty end
elif .login == "cursor[bot]" then
  # Bugbot's review object outlives the check-run, which is read only at the current head: without
  # it, one push after a completed review hides it and an old usage-limit notice stays the newest
  # event, so a working lane reads DOWN (monorepo#4397).
  if .kind == "review" and (body | contains("<!-- BUGBOT_REVIEW -->")) then "bugbot\t\(.at)\tok\t-"
  elif body | contains("usage limit reached") then "bugbot\t\(.at)\tfail\tusage-limit" else empty end
else empty end
JQ

: >"$tmp/events"
if [ -n "$events_file" ]; then
  [ -r "$events_file" ] || unknown "cannot read $events_file"
  cp "$events_file" "$tmp/events"
else
  command -v gh >/dev/null || unknown "gh is required"
  if [ -z "$since" ]; then
    since="$(date -u -v-7d +%Y-%m-%d 2>/dev/null || date -u -d '7 days ago' +%Y-%m-%d)"
  fi
  # The stored sweep is named and headed by the arguments that decide what a sweep reads, so a sweep
  # for other arguments is never reused. Arguments that cannot be a safe file name are not cached.
  # Version the file name too: a still-running older collector must not overwrite this format.
  # v3 excludes unconfirmed empty sweeps written by older concurrent checkouts.
  cache_file="" cache_head="# review-lane-health sweep-v3 org=$org since=$since limit=$limit at="
  if [ "$cache_seconds" -gt 0 ] && [[ "$org" =~ ^[A-Za-z0-9._-]+$ && "$since" =~ ^[0-9-]+$ ]]; then
    cache_file="$cache_dir/$org.$since.$limit.v3.events"
  fi
  # cache_usable — true only for a private regular file of this user whose first line names these
  # arguments and a sweep time within the lifetime, and whose every other line is a well-formed event.
  cache_usable() {
    local first at
    [ -n "$cache_file" ] && [ "$refresh" = 0 ] || return 1
    [ -f "$cache_file" ] && [ ! -L "$cache_file" ] && [ -O "$cache_file" ] && [ -r "$cache_file" ] || return 1
    IFS= read -r first <"$cache_file" || return 1
    [ "${first#"$cache_head"}" != "$first" ] || return 1
    at="${first#"$cache_head"}"
    [[ "$at" =~ ^[0-9]+$ ]] && [ "$at" -le "$now" ] && [ $((now - at)) -le "$cache_seconds" ] || return 1
    awk -F'\t' 'NR == 1 { next }
      !((NF == 4 || NF == 5) && $1 ~ /^(cr|codex|bugbot)$/ && $3 ~ /^(ok|fail|declined)$/ &&
        $2 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/) { bad = 1 }
      END { exit bad }' "$cache_file" || return 1
    cache_at="$at"
  }
  if cache_usable; then
    sed 1d "$cache_file" >"$tmp/events" || unknown "cannot read $cache_file"
    echo "review-lane-health: reusing the sweep taken at epoch $cache_at ($((now - cache_at))s old); --refresh forces a new one" >&2
  else
    gh search prs --owner "$org" --updated ">=$since" --archived=false --sort updated --order desc \
      --limit "$limit" --json repository,number \
      --jq '.[] | "\(.repository.name) \(.number)"' >"$tmp/prs" || unknown "cannot search $org pull requests"
    if [ ! -s "$tmp/prs" ]; then
      # The archived qualifier has returned complete-looking false zeros (#4437).
      # Confirm existence only: never collect or act on archived control rows.
      [[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || unknown 'zero-control date is not ISO-8601'
      zero_query=$(jq -rn --arg org "$org" --arg since "$since" \
        '"org:\($org|@json) is:pr updated:>=\($since)"') || unknown 'cannot construct zero control'
      zero_control=$(gh api search/issues --method GET -f q="$zero_query" -f per_page=1) || unknown 'zero control read failed'
      printf '%s' "$zero_control" | jq -es 'length == 1 and (.[0] |
        .incomplete_results == false and .total_count == 0 and (.items | type == "array" and length == 0))' \
        >/dev/null 2>&1 || unknown 'empty archived-filter discovery not confirmed'
    fi
    collect_prs
    # Every read above succeeded, or the script has already exited UNKNOWN: only a complete sweep is
    # stored. It is dated at this run's start, so it expires no later than its oldest read allows.
    # Storing is best-effort: the verdict below stands on the sweep, not on the cache.
    if [ -n "$cache_file" ]; then
      if (
        umask 077
        mkdir -p "$cache_dir" && part="$(mktemp "$cache_dir/.part.XXXXXX")" || exit 1
        { printf '%s%s\n' "$cache_head" "$now" && cat "$tmp/events"; } >"$part" &&
          mv -f "$part" "$cache_file" || {
          rm -f "$part"
          exit 1
        }
        # The name carries --since, which moves every day: drop what yesterday left behind.
        find "$cache_dir" -maxdepth 1 -type f \( -name '*.events' -o -name '.part.*' \) -mtime +1 \
          -exec rm -f {} + || true
        # Earlier versions kept each REST read here; drop what no older checkout has used for two days.
        [ -L "$cache_dir/http-v1" ] || find "$cache_dir/http-v1" -maxdepth 1 -type f -mtime +2 -exec rm -f {} + || true
      ) 2>/dev/null; then
        :
      else
        echo "review-lane-health: could not store the sweep in $cache_dir; the next call sweeps again" >&2
      fi
    fi
  fi
fi

# to_epoch <ISO-8601 UTC> — BSD and GNU date spell the parse differently.
to_epoch() { date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null || date -u -d "$1" +%s; }

# Classify: per lane, the newest ok, the newest fail (with its cause), the newest usage-limit, and the
# latest stated retry window. CodeRabbit posts each refusal twice (summary and command reply) and only
# one may state the window, so the window comes from the latest refusal that states one, unless it
# ended before the newest refusal.
down=0
for lane in cr codex bugbot; do
  line="$(awk -F'\t' -v l="$lane" '
    $1 == l && $3 == "ok"   && $2 > ok   { ok = $2 }
    $1 == l && $3 == "fail" && $2 > fail { fail = $2; cause = $4 }
    $1 == l && $3 == "fail" && $5 != "" && $5 != "-" && ($2 > win_at || ($2 == win_at && $5 > win)) { win_at = $2; win = $5 }
    $1 == l && $4 == "usage-limit" && $2 > ul { ul = $2 }
    END { if (win < fail) win = ""; printf "%s|%s|%s|%s|%s", ok, fail, cause, ul, win }' "$tmp/events")"
  IFS="|" read -r ok fail cause ul win <<<"$line" || true
  if [ -z "$ok" ] && [ -z "$fail" ]; then
    echo "LANE-HEALTH $lane=NO-EVIDENCE"
    continue
  fi
  if [ -n "$ok" ] && [[ "$ok" > "$fail" || -z "$fail" ]]; then
    echo "LANE-HEALTH $lane=OK last-review $ok"
    continue
  fi
  # Bugbot posts its usage-limit comment moments before the failed check completes, so the check's
  # generic error takes its cause from a usage-limit notice within 15 minutes of it.
  if [ "$cause" = error ] && [ -n "$ul" ]; then
    fail_epoch="$(to_epoch "$fail")" || unknown "unparseable time $fail"
    ul_epoch="$(to_epoch "$ul")" || unknown "unparseable time $ul"
    gap=$((fail_epoch - ul_epoch))
    [ "$gap" -lt 0 ] && gap=$((-gap))
    [ "$gap" -le 900 ] && cause=usage-limit
  fi
  fresh=0
  if [ -n "$ok" ]; then
    ok_epoch="$(to_epoch "$ok")" || unknown "unparseable time $ok"
    [ $((now - ok_epoch)) -le $((stale_hours * 3600)) ] && fresh=1
  fi
  last="${ok:-never}"
  if [ "$cause" = usage-limit ]; then
    echo "LANE-HEALTH $lane=DOWN usage-limit since $fail last-review $last — MAINTAINER-ONLY"
    down=1
  elif [ "$fresh" = 1 ]; then
    # The window the refusal stated, so a later run can tell "retry at T" from "refused an hour ago".
    window=""
    if [ -n "$win" ]; then
      win_epoch="$(to_epoch "$win")" || unknown "unparseable time $win"
      window=" until=$win"
      [ "$now" -ge "$win_epoch" ] && window="$window elapsed"
    fi
    echo "LANE-HEALTH $lane=LIMITED $cause at $fail last-review $last$window"
  else
    echo "LANE-HEALTH $lane=DOWN $cause since $fail last-review $last"
    down=1
  fi
done

# Pull-request-scoped refusals, newest per pull request, after the lane verdicts they do not affect.
awk -F'\t' '$1 == "cr" && $3 == "declined" && $2 > at[$4] { at[$4] = $2 }
  END { for (pr in at) print pr "\t" at[pr] }' "$tmp/events" | sort |
  while IFS=$'\t' read -r pr at; do
    echo "CR-DECLINED $pr at $at — PR-scoped learning; advance this PR to the next lane (MAINTAINER-ONLY removal)"
  done
review_lane_health_finished=1
exit "$down"
