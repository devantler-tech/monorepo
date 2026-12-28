#!/usr/bin/env bash
# Project-level PreToolUse hook: deny a FOREGROUND Bash poll loop on a remote system.
#
# WHY THIS EXISTS (monorepo#5010)
# The tool-call-discipline guide forbids foreground-blocking on a remote wait and names
# `Monitor` as the waiter. The runtime's own busy-wait guard catches only a `sleep N && <poll>`
# chain, so the loop form passes untouched. Measured 2026-11-12T11Z -> 2026-11-13T11Z over the
# 65 scheduled Engineer runs (subagents included): 72 foreground loops that slept while polling,
# blocking 12,385 s (3.4 h) of run wall-clock; 27 of them hit the Bash timeout and were moved to
# the background anyway. The same shape ran at about one per run in October, so the prose alone
# has not changed it.
#
# WHAT IT DENIES
# A Bash call that is not `run_in_background` and holds a loop — `until …`, `while …`, or a
# `for` over a counted range (`$(seq …)`, `{1..N}`) — whose own condition or body runs BOTH a
# `sleep <n>` of 5 s or more and a remote read (`gh`, `kubectl`, `flux`, `talosctl`, `curl`,
# `git ls-remote`, `git fetch`). The loop is found by command position, from its keyword to its
# matching `done`, and heredoc bodies are dropped first, so a script being WRITTEN to a file is
# not judged.
#
# It also denies, with its own reason, an `until`/`while` loop that sleeps 5 s or more and whose
# condition only compares the clock (`until [ "$(date -u +%H%M)" -ge 1130 ]`; a counter beside it
# is allowed). Runs adapted to the remote-loop denial by waiting for a chosen minute, reading
# GitHub once, and waiting again: 70 such loops blocked 11,860 s in the 7 days to 2026-11-14,
# 19 of them in one run right after the runtime refused its `sleep` (monorepo#5043).
#
# A third reason covers a loop that sleeps 5 s or more in a call naming a runtime task output
# file (`.../tasks/<id>.output`). The runtime announces when a backgrounded task finishes, and
# the guide already says never to poll that file, but such a loop reads only a local file, so it
# passed as a local wait. In the 7 days to 2026-11-16 scheduled runs made 112 such calls and
# blocked 18,956 s, the Agent Improver 43 of them (monorepo#5087). The file also counts when the
# tasks directory sits in a variable (`$F/<id>.output`), and `sleep` called by its path
# (`/bin/sleep`) counts as `sleep` for every reason: 4 such calls slipped past in 2026-11-23/24
# (monorepo#5164).
#
# A fourth reason covers the same wait without a loop (monorepo#5494): `sleep 280; gh pr checks 1`,
# `sleep 280; date`, a bare `sleep 118`, `timeout 570 tail --pid=<pid> …; gh pr checks 1` and
# `gh run watch`. The kagent Claude Engineer spent 39 of 69 minutes per run in such calls on
# 26 December 2026. Monitor does not exist there, so the reason names what does: other work, or
# the end of the run. The sleeps of one call count together, from 30 s.
#
# Everything else exits 0: a loop that waits on a local process (the clock may be its deadline),
# a short sampling loop (sleep under 5 s), a `for` over a list of repositories, a settle `sleep` of
# less than 30 s outside any loop, a longer one before purely local work, and every backgrounded call.
#
# MONITOR (monorepo#5028). A `Monitor` call IS the watcher this guard asks for. A hook whose
# matcher is only `Bash` also receives Monitor calls, as tool_name "Bash" with just `command`
# and `description`, which is indistinguishable from a foreground Bash call (payload captured
# on the live runtime, 2026-11-13). Under a matcher that names `Monitor` the same call arrives
# once, as tool_name "Monitor". So settings.json registers this guard under `Bash|Monitor`,
# never `Bash` alone, and the first check below admits every tool that is not Bash.
#
# CODEX has no entry: a Codex hook needs the operator's trust approval (see
# surveyor-hook-dispatch.sh), so that lane keeps the prose rule only.
#
# FAIL DIRECTION, STATED
# This is a wall-clock guard, not a safety control. Missing, empty or unparseable input exits
# 0 so a malformed event never stops a run. A denial exits 2 with the reason on stderr, which
# the runtime shows to the agent.

set -euo pipefail

input=$(cat 2>/dev/null || true)
[ -n "${input}" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

fields=$(printf '%s' "${input}" | jq -r '
  if (.tool_name // "") != "Bash" then "skip"
  elif (.tool_input.run_in_background // false) == true then "skip"
  else "check\n" + (.tool_input.command // "") end' 2>/dev/null || true)
[ "${fields%%$'\n'*}" = check ] || exit 0
cmd=${fields#*$'\n'}

verdict=$(printf '%s\n' "${cmd}" | awk '
  # Drop heredoc bodies: a script written to a file is not executed by this call. A heredoc
  # fed to a shell interpreter IS executed, so its body is kept (hdx).
  hd != "" {
    if ($0 == hd || $0 ~ "^\t*" hd "$") { hd = ""; next }
    if (hdx) text = text " ; " $0
    next
  }
  {
    line = $0
    if (match(line, /(^|[^<])<<-?[[:space:]]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/)) {
      pre = substr(line, 1, RSTART)
      tag = substr(line, RSTART, RLENGTH); sub(/^[^<]?<<-?[[:space:]]*/, "", tag); gsub(/["\047]/, "", tag)
      hd = tag
      hdx = (pre ~ /(^|[;&|[:space:]])(bash|sh|zsh|dash|ksh)([[:space:]]+-[A-Za-z]+)*[[:space:]]*.?$/)
    }
    text = text " ; " line
  }
  END {
    # A runtime task output file named anywhere in the call (before quotes are dropped, so a
    # quoted path still counts) makes a sleeping loop a wait on a background task (#5087).
    # The directory may also be held in a variable (`F=.../tasks; ... $F/<id>.output`, #5164).
    taskf = (text ~ /\/tasks\/[A-Za-z0-9_-]+\.output/ || taskvar(text))
    text = unquote(text)
    waiting = waits(text)
    gsub(/&&|\|\||[;|(){}`]/, " ; ", text)
    n = split(text, t, /[[:space:]]+/)
    found = 0; cmdpos = 1
    for (i = 1; i <= n && !found; i++) {
      w = t[i]
      if (w == "") continue
      if (cmdpos && (w == "until" || w == "while" || (w == "for" && counted(i)))) {
        depth = 0; s = 0; r = 0; cp = 1; c = 0; o = 0; prev = ""
        for (j = i + 1; j <= n; j++) {
          x = t[j]
          if (x == "") continue
          if (cp && x == "do") depth++
          else if (cp && x == "done") { depth--; if (depth <= 0) break }
          # The loop condition (before its first `do`) is a clock wait when `date` is its only
          # command: `[`/`test` operands, `$(`/`$var` words and comparison operators are not
          # commands, and a file test (`[ -f x ]`) or any other command makes it a local wait.
          if (depth == 0 && cp && x != ";") {
            if (x == "date") c = 1
            else if (x != "[" && x != "[[" && x != "test" && x != "!" && x != "]" && x != "]]" && x !~ /^\$/ && x !~ /^-/ && x !~ /^[<>=!]+$/) o = 1
          }
          if (depth == 0 && x ~ /^-[A-Za-z]$/ && (prev == "[" || prev == "[[" || prev == "test" || prev == "!")) o = 1
          prev = x
          # `sleep` called by its path (`/bin/sleep 15`) is the same wait (#5164).
          if (cp && (x == "sleep" || x ~ /^\/([A-Za-z0-9_.-]+\/)*sleep$/) && seconds(t[j + 1]) >= 5) s = 1
          if (cp && (x == "gh" || x == "kubectl" || x == "flux" || x == "talosctl" || x == "curl")) r = 1
          if (cp && x == "git") {
            k = j + 1; if (t[k] == "-C") k += 2
            if (t[k] == "ls-remote" || t[k] == "fetch") r = 1
          }
          cp = (x == ";" || (cp && (x == "do" || x == "then" || x == "else" || x == "if" || x == "elif" || x == "while" || x == "until" || x == "!" || x == "[" || x == "[[" || x ~ /^[A-Za-z_][A-Za-z0-9_]*=/)) || x ~ /=["\047]?\$$/ || x ~ /^["\047]?\$$/ )
        }
        if (s && r) found = 1
        if (s && taskf) task = 1
        if (s && c && !o && w != "for") clock = 1
      }
      cmdpos = (w == ";" || (cmdpos && (w == "do" || w == "then" || w == "else" || w == "if" || w == "elif" || w == "!" || w ~ /^[A-Za-z_][A-Za-z0-9_]*=/)) || w ~ /=["\047]?\$$/ || w ~ /^["\047]?\$$/)
    }
    print (found ? "deny" : task ? "deny-task" : clock ? "deny-clock" : waiting ? "deny-wait" : "allow")
  }
  # Is this call a wait without a loop (#5494)? It is when 30 s or more of `sleep`, or a
  # `tail --pid`, comes before a remote read; when the sleep comes before the output file of a
  # background task (a `{a,b}` list of them is cut at the brace); when after the sleep only the
  # clock is read; when the call does nothing but sleep; or when it is `gh run watch` or
  # `gh pr checks --watch`.
  # A sleep in an `until`/`while` loop is judged by the loop rules above, and one in the
  # background holds nothing up.
  function waits(s,   t, n, i, j, w, cp, kinds, slept, piped, clock, later, other, words) {
    while (match(s, /\([^()]*\)[[:space:]]*&([^&]|$)/)) s = substr(s, 1, RSTART - 1) " ; " substr(s, RSTART + RLENGTH)
    gsub(/&&|\|\||[;|(){}`]/, " ; ", s)
    n = split(s, t, /[[:space:]]+/)
    cp = 1; kinds = ""
    for (i = 1; i <= n; i++) {
      w = t[i]
      if (w == "") continue
      if (w == ";" || w == "&") { cp = 1; continue }
      if (!cp) { cp = (w ~ /=["\047]?\$$/ || w ~ /^["\047]?\$$/); continue }
      if (w ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || w == "do" || w == "then" || w == "else" || w == "if" || w == "elif" || w == "!") continue
      if (w == "until" || w == "while") { kinds = kinds "w"; continue }
      if (w == "for") { kinds = kinds "f"; cp = 0; continue }
      if (w == "done") { kinds = substr(kinds, 1, length(kinds) - 1); cp = 0; continue }
      # A wrapper runs the command that follows its own options.
      if (w == "timeout" || w == "gtimeout" || w == "nice" || w == "command" || w == "time" || w == "exec") {
        while (t[i + 1] ~ /^-/) { i++; if (t[i] ~ /^-[nks]$/) i++ }
        if (w ~ /timeout$/) i++
        continue
      }
      cp = 0
      words = ""
      for (j = i + 1; j <= n && t[j] != ";" && t[j] != "&"; j++) words = words " " t[j]
      if (w == "sleep" || w ~ /^\/([A-Za-z0-9_.-]+\/)*sleep$/) {
        if (kinds !~ /w/ && t[j] != "&" && words !~ /[^>&]&$/) { slept += seconds(t[i + 1]); clock = later = 0 }
        continue
      }
      if (w == "tail" && words ~ / --pid/) { if (kinds !~ /w/) piped = 1; later = other = 1; continue }
      if (w == "gh" && (words ~ /^ run watch( |$)/ || words ~ /^ pr checks .*--watch( |$)/)) return 1
      if (slept >= 30 && words ~ /\/tasks\/([^ ]*\.output|$)/) return 1
      if (slept >= 30 || piped) {
        if (w == "gh" || w == "kubectl" || w == "flux" || w == "talosctl") return 1
        if (w == "curl" && words !~ /localhost|127\.0\.0\.1|\[::1\]/) return 1
        if (w == "git" && words ~ /^( -C [^ ]+)? (ls-remote|fetch)( |$)/) return 1
      }
      if (w == "date") clock = 1
      else if (w !~ /^(echo|printf|cd|true|:|#.*)$/) later = other = 1
    }
    return slept >= 30 && (!other || (clock && !later))
  }
  # Quoted text is an argument, never a command: drop single-quoted text, and keep only the
  # command substitutions ($(...) and backticks) inside double quotes, which the shell runs.
  # The one exception is the script argument of `<shell> -c`, which IS run: it is kept whole.
  function unquote(s,   out, i, c, q, d, b, x, rest, e) {
    out = ""; q = ""; d = 0; b = 0; x = 0
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (x) { if (c == q) { q = ""; x = 0; out = out " ; " } else out = out c; continue }
      if (q == "\047") { if (c == "\047") q = ""; continue }
      if (q == "\"") {
        if (c == "\\") { i++; continue }
        if (d > 0) {
          out = out c
          if (c == "(") d++
          else if (c == ")") d--
          continue
        }
        if (b) { out = out c; if (c == "`") b = 0; continue }
        if (c == "$" && substr(s, i + 1, 1) == "(") { out = out "$("; i++; d = 1; continue }
        if (c == "`") { out = out c; b = 1; continue }
        if (c == "\"") { q = ""; continue }
        continue
      }
      if (c == "\\") { out = out c substr(s, i + 1, 1); i++; continue }
      if (c == "\047" || c == "\"") {
        # A quoted number ("30", "30s", or single-quoted) is still an operand such as a sleep duration:
        # keep it, but only when the quoted literal is the WHOLE word. A fragment glued to another
        # (`"$delay""30"`) is part of a value this scanner cannot evaluate, so it is not a number.
        rest = substr(s, i + 1); e = index(rest, c)
        if (e > 1 && substr(rest, 1, e - 1) ~ /^[0-9][0-9.]*[smhd]?$/ &&
            (i == 1 || substr(s, i - 1, 1) ~ /[[:space:];&|(]/) &&
            (i + e + 1 > length(s) || substr(s, i + e + 1, 1) ~ /[[:space:];&|)<>]/)) {
          out = out substr(rest, 1, e - 1); i += e; continue
        }
        q = c
        if (out ~ /(^|[^A-Za-z0-9_])(bash|sh|zsh|dash|ksh)([[:space:]]+-[A-Za-z]+)*[[:space:]]+-[A-Za-z]*c[[:space:]]+$/) { x = 1; out = out " ; " }
        continue
      }
      out = out c
    }
    return out
  }
  # A sleep operand in seconds, honouring the s/m/h/d suffix `sleep` accepts (`1m` is 60, not 1).
  # Anything else is a value this scanner cannot evaluate, so it counts as zero.
  function seconds(w,   u) {
    sub(/[<>&].*$/, "", w)   # `sleep 30>/dev/null`: a redirection is not part of the operand
    if (w !~ /^[0-9][0-9.]*[smhd]?$/) return 0
    u = substr(w, length(w))
    return (w + 0) * (u == "m" ? 60 : u == "h" ? 3600 : u == "d" ? 86400 : 1)
  }
  # A variable assigned a tasks directory (`F=.../tasks` or `.../tasks/`, quoted or not) whose
  # own `$F/<name>.output` or `${F}/<name>.output` the call names (#5164). An `.output` file in
  # another variable is not a task output.
  function taskvar(s,   r, nm) {
    r = s
    while (match(r, /[A-Za-z_][A-Za-z0-9_]*=["\047]?[^[:space:];&|"\047]*\/tasks\/?["\047]?([;&|[:space:]]|$)/)) {
      nm = substr(r, RSTART, RLENGTH); sub(/=.*/, "", nm)
      if (s ~ ("[$][{]?" nm "[}]?/[A-Za-z0-9_-]+[.]output")) return 1
      r = substr(r, RSTART + RLENGTH)
    }
    return 0
  }
  function counted(i,   j) {
    for (j = i + 1; j <= n && t[j] != "do"; j++)
      if (t[j] == "seq" || t[j] ~ /^[0-9]+\.\.[0-9]+$/) return 1
    return 0
  }
' 2>/dev/null || echo allow)

if [ "${verdict}" = deny ]; then
  cat >&2 <<'EOF'
deny: foreground remote poll loop. A loop that sleeps while polling GitHub or a cluster blocks
the run until it times out (.claude/guides/tool-call-discipline.md, "NEVER foreground-block on a
remote wait"). Arm ONE watcher instead and go do other work: the Monitor tool with this
until-loop. Only a run without Monitor uses run_in_background, for one call that ends when its
condition holds. In a delegated run, make one bounded read of the condition, or stop and report
the state to your parent.
EOF
  exit 2
fi
if [ "${verdict}" = deny-task ]; then
  cat >&2 <<'EOF'
deny: foreground wait on a background task. A loop that sleeps while it re-reads a background
task's output file blocks the run for nothing: the runtime announces when that task finishes
(.claude/guides/tool-call-discipline.md, "NEVER foreground-block on a remote wait"). Go do other
work and act on the notification. To wait for a line the task prints, give this same loop to the
Monitor tool. Only a run without Monitor uses run_in_background, for one call that ends when its
condition holds.
EOF
  exit 2
fi
if [ "${verdict}" = deny-clock ]; then
  cat >&2 <<'EOF'
deny: foreground clock-wait loop. A loop that only sleeps until a clock time blocks the run just
as a poll loop does (.claude/guides/tool-call-discipline.md, "NEVER foreground-block on a remote
wait"), and waiting for a minute and then reading GitHub once is the same wait cut into pieces.
Do other work and arm ONE watcher for the condition itself: the Monitor tool. Only a run
without Monitor uses run_in_background, for one call that ends when its condition holds. In a
delegated run with nothing else to do, stop and report the state to your parent.
EOF
  exit 2
fi
if [ "${verdict}" = deny-wait ]; then
  cat >&2 <<'EOF'
deny: foreground wait. Sleeping here and then reading GitHub, a cluster, a background task
or the clock blocks the run just as a poll loop does (.claude/guides/tool-call-discipline.md,
"NEVER foreground-block on a remote wait"). A shorter sleep, or the sleep in a call of its own, is the same wait. Do other work now and
read the state once afterwards. If nothing else is actionable, end the run: the item stays first for
the next one. In a delegated run, stop and report the state to your parent.
EOF
  exit 2
fi
exit 0
