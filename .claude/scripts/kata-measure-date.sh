#!/usr/bin/env bash
# kata-measure-date.sh — decide whether ONE Kata issue has reached its named measurement date
# (monorepo#2838).
#
# WHY THIS EXISTS
#   A Kata is not actionable until its named measurement date (contract skip reason (d)). The
#   survey used to read that date by eye, and on 2026-08-14 it reported both open Katas as past
#   due from each issue's createdAt; one was two days from its real date. Kata bodies had named
#   their date in free prose ("measure by", "First measurement date:", "Follow-up date:"), so no
#   reader could find it reliably. The contract now gives the date one structured line in the
#   issue body, updated in place when the date moves:
#       **Measure on:** YYYY-MM-DD
#   This helper reads that line and nothing else — never createdAt, never a date in prose.
#
#   DELIVERY COMES FIRST (monorepo#3619). Skip reason (d) covers a DELIVERED experiment waiting
#   for its date. A future date alone used to exclude a Kata, so one that carries its own
#   undelivered actions was hidden until its date arrived with nothing to measure. A future date
#   is therefore NOT-DUE only when the skip hides nothing, in one of two ways:
#     - the Kata has at least one OPEN sub-issue: its remaining delivery work lives there and
#       stays selectable; or
#     - its body carries the line the delivering run writes when the Kata's own actions are done:
#           **Delivered on:** YYYY-MM-DD
#       with a date, in UTC, that is today or earlier.
#   With neither, the verdict is UNDELIVERED: the Kata is delivery work, never a skip. That
#   includes a Kata whose sub-issues have all CLOSED. A closed child proves only that the child
#   closed, and the Kata can carry actions no child covered, so its delivery is then recorded by
#   the line.
#
# USAGE
#   gh api repos/devantler-tech/<repo>/issues/<n> --jq '{body:(.body // ""),sub_issues:.sub_issues_summary}' | kata-measure-date.sh --input -
#
#   --input -  REQUIRED: stdin is ONE JSON object with the string key `body` and, optionally,
#              `today` (YYYY-MM-DD; default the current UTC date) and `sub_issues` (the forge's
#              sub-issue summary for the Kata: an object whose `total` and `completed` are whole
#              numbers with completed <= total). A null or absent summary is not a count of
#              zero: when the verdict depends on it, the read is incomplete and the helper exits
#              2 with no verdict. This is the only shape the surveyor's read-only guard admits
#              for a declared helper.
#   --lines -  the same for many issues at once: stdin holds any number of such objects, and stdout
#              gets one line for each, in their order: the exit code --input would give, then its
#              verdict if it has one. The exit code is 0, or 2 when stdin is not JSON. It starts as
#              many programs for a hundred issues as for one, and board-flow-fields.sh needs that:
#              one call for each issue took minutes in the agents' sandbox (monorepo#5788).
#
# OUTPUT (one line on stdout)
#   DUE <date>                 the named date is today or earlier: measuring is actionable now
#   NOT-DUE <date>             the named date is still in the future, and an open sub-issue or a
#                              delivery line means the skip hides nothing: skip reason (d) applies
#   UNDELIVERED <date>         the named date is still in the future, with no open sub-issue and no
#                              delivery line: the Kata is delivery work, and (d) does NOT apply
#   UNKNOWN missing            no `**Measure on:**` line (a quoted `> ` line does not count)
#   UNKNOWN malformed          a line whose value is empty or not one real calendar date as
#                              YYYY-MM-DD, or a line that stands where it cannot be read
#   UNKNOWN conflicting <a,b>  two different dates; the helper never picks one
#   UNKNOWN malformed-delivery / UNKNOWN conflicting-delivery <a,b>
#                              the same two faults on a `**Delivered on:**` line
#
# WHERE A LINE COUNTS
#   Each date line is read only where both of these hold. It starts a paragraph: it is the
#   body's first line, follows a blank line, or stands directly under the other date line. And
#   it stands above any code fence and above anything in angle brackets that could be HTML, a
#   <placeholder> in inline code included. Anywhere else it is reported as malformed rather than
#   guessed at, so the simple place for the two lines is near the top of the body. A line that is
#   quoted or indented as code is not a date line at all.
#
# EXIT CODES
#   0  the Kata is actionable now: DUE (measure it) or UNDELIVERED (deliver it); stdout says which
#   1  NOT-DUE: skip reason (d) applies. A caller that skips on exit 1 therefore never skips an
#      undelivered Kata.
#   2  UNKNOWN, a usage error, or unreadable input, including a sub-issue summary the verdict needs
#      and the read did not carry. The caller reports an UNKNOWN verdict for its line to be
#      repaired, and a read with no verdict as failed; neither is ever read as due or as not-due.
set -euo pipefail

usage() {
  sed -n '/^# USAGE$/,/^set -euo pipefail$/p' "$0" | sed '$d' >&2
  exit 2
}

if [ "$#" -ne 2 ] || [ "$2" != "-" ]; then
  usage
fi
case "$1" in
--input) many=no ;;
--lines) many=yes ;;
*) usage ;;
esac
command -v jq >/dev/null 2>&1 || {
  echo "kata-measure-date: jq is required" >&2
  exit 2
}

payload="$(cat)" || exit 2
unreadable="kata-measure-date: stdin must be one JSON object with a string body, an optional YYYY-MM-DD today and an optional sub_issues summary whose total and completed are whole numbers"

# is_calendar_date <value> — true only for a YYYY-MM-DD date that exists on the calendar, so a
# well-shaped impossible date such as 2026-02-30 is never compared as if it were one.
is_calendar_date() {
  [[ "$1" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]] || return 1
  local y=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]})) last
  case "$m" in
  1 | 3 | 5 | 7 | 8 | 10 | 12) last=31 ;;
  4 | 6 | 9 | 11) last=30 ;;
  2) if { [ $((y % 4)) -eq 0 ] && [ $((y % 100)) -ne 0 ]; } || [ $((y % 400)) -eq 0 ]; then last=29; else last=28; fi ;;
  *) return 1 ;;
  esac
  [ "$d" -ge 1 ] && [ "$d" -le "$last" ]
}

# split_issues — one line "h<readable yes|no> <today or -> <open sub-issue yes|no|unknown>" for each
# issue, then its body with a "b" before every line, so no body can look like the start of an issue.
# A sub-issue summary the read did not carry is "unknown", never a count of zero. The count is
# subtracted inside jq: it may print as `1.0`, which a shell integer test would reject.
split_issues() {
  jq -sr --arg many "${many}" '
    if $many == "no" and length != 1 then error("not one object") else .[] end
    | if type == "object"
        and (keys - ["body", "today", "sub_issues"] | length == 0)
        and (.body | type == "string")
        and ((has("today") | not) or (.today | type == "string" and test("^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$")))
        and ((has("sub_issues") | not) or .sub_issues == null
             or (.sub_issues | type == "object"
                 and ([.total, .completed] | all(type == "number" and . >= 0 and . <= 100000 and . == floor))
                 and .completed <= .total))
      then "hyes \(.today // "-") \(if .sub_issues == null then "unknown"
          elif (.sub_issues.total - .sub_issues.completed) >= 1 then "yes" else "no" end)",
        (.body | split("\n")[] | "b" + .)
      else "hno - unknown" end' <<<"${payload}" 2>/dev/null
}

# marked_values — reads split_issues and prints, for each issue, "i" and the rest of its first line, then
# every value on a `**Measure on:**` ("m <value>") or `**Delivered on:**` ("d <value>") line of the body,
# CRLF endings removed.
#
# WHERE A LINE COUNTS is a whitelist with two conditions, and no Markdown is parsed to apply it.
#   1. The line starts a paragraph: it is the body's first line, follows a blank line, or stands
#      directly under the other date line. A blank line ends a paragraph and a quote's lazy
#      continuation alike, so the line after it is a block of its own.
#   2. Nothing above it in the body could be a code fence or HTML. Those are the only things
#      that reach past a blank line: a fence shows a later line as code, an HTML block shows it
#      as raw text, an HTML comment removes it and everything after it from the page, and some
#      tags left open (<select> is one) strip the formatting from all that follows.
# A date line that fails either condition is not guessed at and not dropped. It prints a
# placeholder that is no date, so the verdict is UNKNOWN malformed and the line gets moved. That
# includes an example of the line inside a fence: write examples inline, quoted or indented.
#
# This rule replaced a scanner that followed fences, HTML blocks and comments through the body so
# that a line below one could still count. Four review rounds each found another construct it
# placed wrongly, and by then it was a 290-line parser. Whether a line below a fence or HTML is
# on the page depends on container and renderer details that a line scanner cannot settle, so the
# rule no longer asks. Checked against the forge's own renderer (POST /markdown) on 2026-10-07:
# over 261 body shapes, no line counted here was missing from the page as a rendered bold label.
#
# "Could be" is drawn wide on purpose. A possible fence is any line whose first characters, after
# indentation and quote or list markers, are ``` or ~~~. Possible HTML is a < followed by a
# letter, /, ! or ? anywhere on a line, which takes in a tag inside a code span, an autolink and
# `a <b` in prose. The cost is a line reported for moving, never a line counted wrongly, and the
# remedy is always the same: put the two date lines first. One exception is exact: a line that is
# one whole HTML comment opens nothing, and such marker comments are common in issue bodies.
# A line quoted with `>` or indented four spaces or a tab (a code block) is not a date line at all.
#
# The patterns spell out "up to three spaces" as ` ? ? ?`, and a date digit by digit, because the
# awk on CI's runners has no {n,m} intervals.
# A NUL byte is replaced by another control character first. BSD awk ends a line at a NUL, which
# would hide the rest of that line (trailing words that make a value malformed) from the scan. It
# is replaced, never deleted: deleting one inside `2026-0<NUL>9-20` would join the pieces into a
# date nobody wrote.
marked_values() {
  tr '\000' '\001' | awk '
  BEGIN {
    measure = "^ ? ? ?\\*\\*Measure on:\\*\\*"
    # Either date line, and one that is nothing but its label and a date-shaped value. Only the
    # second keeps the next line at a paragraph start: any other text could open an inline span
    # (a code span, a link) that runs on into the line below.
    dateline = "^ ? ? ?\\*\\*(Measure on|Delivered on):\\*\\*"
    whole = dateline "[ \t]*[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][ \t]*$"
    # Indentation, then any run of quote markers and list markers, then a fence run.
    fence = "^[ \t]*((>|([-+*]|[0-9]+[.)])[ \t])[ \t]*)*(```|~~~)"
    # A < that could start a tag, a closing tag, a comment, a declaration or an instruction.
    angle = "<[A-Za-z/!?]"
  }
  # whole_comment(line): is the line one complete HTML comment and nothing else?
  function whole_comment(s,    p) {
    sub(/^[ \t]+/, "", s)
    if (substr(s, 1, 4) != "<!--") return 0
    s = substr(s, 5)
    p = index(s, "-->")
    # Nothing after the comment, and no < or > inside it. `<!-->` and `--!>` end a comment early,
    # and whatever stands after that on the line is raw HTML again.
    return (p > 0 && substr(s, p + 3) ~ /^[ \t]*$/ && substr(s, 1, p - 1) !~ /[<>]/)
  }
  function report(value) { print ($0 ~ measure ? "m " : "d ") value }
  # The first line of an issue. Nothing the scan learned from the one before it may stay.
  /^h/ { print "i " substr($0, 2); below = 0; fresh = 1; next }
  { $0 = substr($0, 2); sub(/\r$/, "") }
  # From the first possible fence or HTML on, nothing can be placed. A date line on that line or
  # below it is reported.
  !below && ($0 ~ fence || $0 ~ angle) && !whole_comment($0) { below = 1 }
  below {
    if ($0 ~ dateline) report("(misplaced)")
    next
  }
  /^[ \t]*$/ { fresh = 1; next }
  $0 ~ dateline {
    starts = fresh
    fresh = (starts && $0 ~ whole)
    v = $0
    sub(dateline "[ \t]*", "", v)
    sub(/[ \t]+$/, "", v)
    # A line that does not start a paragraph, and an empty value, each become a placeholder
    # that is no date. Validation must see both: neither may be dropped.
    if (!starts) report("(misplaced)")
    else report(v == "" ? "(empty)" : v)
    next
  }
  { fresh = 0 }'
}

# one_date <values> <unknown-suffix> — sets `found` to the single calendar date among the values, one on
# each line, or to nothing when there are none. It fails with an UNKNOWN verdict on a value that is not a
# calendar date or on two different dates: the helper never picks one.
one_date() {
  local values="${1%$'\n'}" value several=no
  found=""
  [ -n "${values}" ] || return 0
  while IFS= read -r value; do
    is_calendar_date "${value}" || {
      verdict="UNKNOWN malformed$2"
      return 1
    }
    [ -z "${found}" ] || [ "${value}" = "${found}" ] || several=yes
    found="${value}"
  done <<<"${values}"
  if [ "${several}" = yes ]; then
    verdict="UNKNOWN conflicting$2 $(sort -u <<<"${values}" | paste -sd, -)"
    return 1
  fi
}

# judge — sets `verdict` and `code` for the issue in `readable`, `today`, `open_child`, `measure` and
# `delivered`. It starts no program for an issue without two different dates, because the sandbox the
# agents run in is slow at that (monorepo#5788).
judge() {
  local measure_on delivered_on hides_nothing
  verdict="" code=2
  if [ "${readable}" != yes ]; then
    echo "${unreadable}" >&2
    return 0
  fi
  if [ "${today}" = - ]; then
    today="${utc_today}"
  elif ! is_calendar_date "${today}"; then
    echo "kata-measure-date: today is not a calendar date: ${today}" >&2
    return 0
  fi

  one_date "${measure}" "" || return 0
  measure_on="${found}"
  if [ -z "${measure_on}" ]; then
    verdict="UNKNOWN missing"
    return 0
  fi
  if [[ ! "${measure_on}" > "${today}" ]]; then
    verdict="DUE ${measure_on}" code=0
    return 0
  fi

  # The date is still ahead. That is skip reason (d) only when the skip hides nothing, so that is
  # established before the Kata may be called not due (monorepo#3619).
  one_date "${delivered}" "-delivery" || return 0
  delivered_on="${found}"
  hides_nothing=no
  # A delivery date still ahead records an intention, not a delivery.
  if [ -n "${delivered_on}" ] && [[ ! "${delivered_on}" > "${today}" ]]; then
    hides_nothing=yes
  fi
  if [ "${hides_nothing}" = yes ]; then
    verdict="NOT-DUE ${measure_on}" code=1
    return 0
  fi
  # No delivery line, so the verdict now rests on the sub-issues. An OPEN one carries the remaining
  # delivery work and stays selectable; a closed one proves only that it closed. A summary the read
  # did not carry is not a count of zero: calling the Kata undelivered on it could select a parent
  # whose open child already holds the work, so the read is incomplete and gets no verdict.
  case "${open_child}" in
  yes) verdict="NOT-DUE ${measure_on}" code=1 ;;
  no) verdict="UNDELIVERED ${measure_on}" code=0 ;;
  *) echo "kata-measure-date: the verdict needs the sub-issue summary, and stdin did not carry one" >&2 ;;
  esac
}

# answer — judges the issue that was read, if there is one, and prints its verdict.
answer() {
  [ -n "${readable}" ] || return 0
  judge
  if [ "${many}" = yes ]; then
    printf '%s\n' "${code}${verdict:+ ${verdict}}"
  elif [ -n "${verdict}" ]; then
    printf '%s\n' "${verdict}"
  fi
}

utc_today="$(date -u +%Y-%m-%d)"
# Input that could not be scanned is unreadable, never "no such line".
rows="$(split_issues | marked_values)" || {
  echo "${unreadable}" >&2
  exit 2
}
readable="" today="" open_child="" measure="" delivered="" code=0
while IFS= read -r row; do
  case "${row}" in
  "i "*)
    answer
    read -r readable today open_child <<<"${row#i }"
    measure="" delivered=""
    ;;
  "m "*) measure="${measure}${row#m }"$'\n' ;;
  "d "*) delivered="${delivered}${row#d }"$'\n' ;;
  esac
done <<<"${rows}"
answer
[ "${many}" = yes ] || exit "${code}"
