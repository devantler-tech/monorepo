#!/usr/bin/env bash
# coderabbit-review-verdict.sh — decide whether ONE CodeRabbit review OBJECT is a finding-free
# review of ONE exact head (monorepo#2768).
#
# WHY THIS EXISTS
#   AGENTS.md accepts a current-head CodeRabbit review object as a green-review artifact only when
#   it is POSITIVELY identified as a review. Until this helper, that rule lived only in prose, and a
#   prose pin cannot tell a correct rule from a wrong one. The measured traps it encodes:
#     - an EMPTY object is a reply container, never a review, whatever its `commit_id`
#       (16 of 19 CodeRabbit objects at merged heads, 2026-08-07);
#     - a real review body starts with an agent-hint HTML comment, so the marker must be matched
#       after stripping LEADING comments and whitespace — but only leading ones, anchored
#       (2026-08-13: four real reviews, none began with the marker);
#     - a review whose findings all sit outside the diff opens with the outside-diff CAUTION block
#       and carries no marker at all, and always carries a finding (monorepo#2748);
#     - a finding in a collapsed section counts, except `🔇 Additional comments` (informational);
#     - a `… comments` section title whose count is in neither known shape is UNKNOWN, never zero
#       (monorepo#5091);
#     - a finding-shaped title inside that informational section blocks the green: balanced quoted
#       tags can pull a real section inside it, and no tag walk can tell (monorepo#3571 review);
#     - a did-not-run marker blocks the green but never discards a finding (monorepo#2764);
#     - since about 2026-12-06 CodeRabbit names a findings layout in a leading comment,
#       `<!-- actionable-findings-layout:v1 -->`, and drops the count marker (monorepo#5360). Its
#       openings changed three times in ten days (`## Actionable comments`, then
#       `**N actionable comments inline**` with `### Outside the diff (N)`, then `## Review comments`
#       with `#### Inline Comments` and `#### Architecture Findings`), but every finding kept a marker
#       of its own: `<!-- actionable-inline:<hash> -->`, `<!-- actionable-architecture-row:start -->`,
#       or `<!-- cr-comment:v1:<id> -->` outside `Additional comments`. So the layout comment
#       identifies the review and those markers are counted. A finding-free run posts no review
#       object in this layout (its green is the summary comment), so a layout review with no
#       counted finding is UNKNOWN, never GREEN, even when it says the review did not run, and so
#       is any other layout version or spelling: findings it cannot read are never discarded.
#
# USAGE
#   coderabbit-review-verdict.sh --input -
#   stdin: ONE JSON object with exactly the string keys `head`, `author`, `commit_id` and `body`,
#          e.g. from `gh api repos/<o>/<r>/pulls/<n>/reviews/<id> --jq '{head:"<headRefOid>",
#          author:.user.login, commit_id:.commit_id, body:(.body // "")}'`.
#   `head` and `commit_id` must be full 40-character lowercase shas.
#   The caller still owns the freshness bind (submitted after the authenticated request for this
#   head) and every other pentad surface (threads, CI, conflicts); this judges one object only.
#
# OUTPUT (one line on stdout)
#   GREEN            an identified CodeRabbit review of --head with zero actionable findings
#   FINDINGS <n>     an identified review carrying <n> findings (actionable + finding sections, or
#                    the per-finding markers of the findings layout if there are more of those)
#   NONE <reason>    not a review result for this head; <reason> is one of not-coderabbit,
#                    other-head, empty-container, not-a-review, did-not-run, unbalanced-sections,
#                    hidden-finding-sections
#   UNKNOWN <reason> an identified review whose result cannot be read; <reason> is one of
#                    unparsable-section-title (a `… comments` title whose count cannot be read),
#                    uncounted-findings (a findings-layout review with no finding marker) or
#                    unknown-layout (a findings layout other than the exact v1 comment)
#
# EXIT CODES
#   0  GREEN
#   1  FINDINGS or NONE
#   2  UNKNOWN, or a usage error or malformed input — nothing was judged
set -euo pipefail

usage() {
  sed -n '34,58p' "$0" >&2
  exit 2
}

[ "$#" -eq 2 ] && [ "$1" = "--input" ] && [ "$2" = "-" ] || usage
command -v jq >/dev/null 2>&1 || {
  echo "coderabbit-review-verdict: jq is required" >&2
  exit 2
}

payload="$(cat)" || exit 2
jq -se 'length == 1 and (.[0] | type == "object"
    and (keys == ["author", "body", "commit_id", "head"])
    and ([.head, .commit_id] | all(type == "string" and length == 40 and (test("[^0-9a-f]") | not)))
    and (.author | type == "string") and (.body | type == "string"))' \
  <<<"$payload" >/dev/null 2>&1 || {
  echo "coderabbit-review-verdict: stdin must be one JSON object with exactly the string keys author, body, commit_id and head (full lowercase shas)" >&2
  exit 2
}

# One jq program decides; bash only maps the line to an exit status.
result="$(jq -r '
  # Strip LEADING HTML comments and whitespace only. An unterminated comment stops the strip
  # rather than consuming the body, so the anchored test below then fails closed.
  # A regex, not index/1: index returns a byte offset on multibyte text, so slicing by it would
  # cut an emoji-bearing comment in the wrong place.
  def strip:
    sub("^\\s+"; "")
    | if test("^<!--[\\s\\S]*?-->") then sub("^<!--[\\s\\S]*?-->"; "") | strip else . end;
  # The same leading comments as a list. Only these name a layout: the same text further in is data.
  def leading:
    if test("^\\s*<!--[\\s\\S]*?-->") then
      [capture("^\\s*(?<c><!--[\\s\\S]*?-->)").c] + (sub("^\\s*<!--[\\s\\S]*?-->"; "") | leading)
    else [] end;

  # CodeRabbit titles a section either "<emoji> <Category> comments (N)" or, in its icon format,
  # "<picture>…</picture> <Category> comments: N" (monorepo#5091). Both shapes are counted, so a
  # finding section in either one can never read as zero.
  def iconless: sub("^<summary><picture>.*?</picture>\\s*"; "<summary>");
  def section_count: [iconless | scan("^<summary>[^<]*comments(?: \\(([0-9]+)\\)|: ([0-9]+))</summary>$") | (.[0] // .[1]) | tonumber] | add // 0;
  # The informational section, in either shape. Only this exact category is excluded.
  def informational: test("^<summary>🔇 Additional comments \\(") or test("^<summary><picture>.*?</picture>\\s*Additional comments: [0-9]+</summary>$");
  # A title naming a comments category in a shape neither count form reads. Counting it as zero
  # would let an unread finding section read green, so it makes the verdict UNKNOWN. This is an
  # allow-list: any title using the word "comments" must be one of the two count shapes. Only a
  # file path, where the word runs on into a name (`comments.go`, `comments/`), is not a title.
  def unparsable: (iconless | test("comments(?![A-Za-z0-9_./-])"))
    and ((iconless | test("^<summary>[^<]*comments(?: \\([0-9]+\\)|: [0-9]+)</summary>$")) | not);

  .body as $body
  | ($body | strip) as $lead
  | ($lead | test("^\\*\\*Actionable comments posted: [0-9]+\\*\\*")) as $marker
  | ($lead | test("^> \\[!CAUTION\\][ \\t]*\\r?\\n> Some comments are outside the diff")) as $outside
  | ($body | leading) as $comments
  | ($comments | any(. == "<!-- actionable-findings-layout:v1 -->")) as $layout
  # Any spelling of a layout comment other than the exact v1 one is a layout this helper cannot read.
  | ($comments | any(test("^<!--\\s*actionable-findings-layout"))) as $any_layout
  # The count is read from the anchored marker only; a marker whose count cannot be parsed fails
  # the $marker test above, so an unknown count can never read as zero.
  | ([$lead | scan("^\\*\\*Actionable comments posted: ([0-9]+)\\*\\*") | .[0] | tonumber] | first // 0) as $actionable
  # Walk the <details> nesting: everything inside the informational section is skipped, because it
  # can quote changed code carrying finding-shaped summaries. Counting resumes once it closes.
  # Sections are read from $lead: leading comments are metadata. The did-not-run scan below keeps
  # the full $body, because the CodeRabbit rate-limit marker is itself a comment.
  # In the findings layout every finding carries a marker of its own, and they ride the same walk:
  # a `cr-comment` inside `Additional comments` (informational) is skipped, one under
  # `Outside the diff` counts. Older layouts put `cr-comment` on section-counted findings too, so
  # the count below is the larger of the two, never their sum.
  | ([$lead | scan("<details[^>]*>|</details>|<summary>(?:<picture>.*?</picture>)?[^<]*</summary>|<!-- (?:actionable-inline:[0-9a-f]+|actionable-architecture-row:start|cr-comment:v1:[0-9a-f]+) -->")]
      | reduce .[] as $t ({d: 0, skip: null, n: 0, marks: 0, under: false, hidden: 0, odd: 0};
          if ($t | startswith("</details")) then
            (if .skip != null and .d <= .skip then .skip = null else . end) | .d -= 1 | (if .d < 0 then .under = true else . end)
          elif ($t | startswith("<details")) then .d += 1
          elif ($t | startswith("<!--")) then (if .skip == null then .marks += 1 else . end)
          # Inside the skipped section, a finding-shaped title is only COUNTED, never trusted: it may be
          # quoted text, or a real section that balanced quoted tags pulled inside the skip.
          elif .skip != null then .hidden += ($t | section_count)
          elif ($t | informational) then
            (if .d > 0 then .skip = .d else . end)
          else .n += ($t | section_count) | .odd += (if ($t | unparsable) then 1 else 0 end)
          end)) as $walk
  | $walk.n as $sections
  # Quoted code can carry an unmatched literal tag, which leaves the walk unbalanced. A skip that
  # never closed may have hidden a real section after it, so an unbalanced walk is never GREEN.
  # A close before its open (depth below zero) is unbalanced too, even if the depth returns to zero.
  | ($walk.d == 0 and $walk.skip == null and ($walk.under | not)) as $balanced
  # A marked finding inside a counted section would be counted twice by a sum.
  | ([$actionable + $sections, $walk.marks] | max) as $n
  # Only did-not-run markers owned by CodeRabbit count: its structural comment, or a service-shell
  # heading at the start of a line. Prose anywhere in a review can quote those phrases.
  | ($body | test("rate limited by coderabbit\\.ai -->|(\\A|\\n)(> )?#+ (Review limit reached|Review failed|Review skipped)")) as $notrun
  | if .author != "coderabbitai[bot]" then "NONE not-coderabbit"
    elif .commit_id != .head then "NONE other-head"
    elif ($lead | length) == 0 then "NONE empty-container"
    # A layout this helper does not know is a review it cannot read, not an absent one.
    elif $any_layout and ($layout | not) then "UNKNOWN unknown-layout"
    elif ($marker or $outside or $layout | not) then "NONE not-a-review"
    elif $n > 0 then "FINDINGS \($n)"
    # The outside-diff shape always carries a finding; a zero count there is a parse miss, not a green.
    elif $outside then "FINDINGS 1"
    elif $walk.odd > 0 then "UNKNOWN unparsable-section-title"
    # The findings layout has no finding-free shape: a clean run posts no review object, only the
    # summary comment. A layout review with no counted finding is therefore unread, never green,
    # and a did-not-run marker beside it cannot vouch for findings whose markers went uncounted.
    elif $layout then "UNKNOWN uncounted-findings"
    elif $notrun then "NONE did-not-run"
    elif ($balanced | not) then "NONE unbalanced-sections"
    # No tag walk can tell quoted tags from real ones, so GREEN needs no finding-shaped title anywhere.
    elif $walk.hidden > 0 then "NONE hidden-finding-sections"
    else "GREEN" end
' <<<"$payload")" || exit 2

printf '%s\n' "$result"
case "${result}" in
GREEN) exit 0 ;;
UNKNOWN*) exit 2 ;;
*) exit 1 ;;
esac
