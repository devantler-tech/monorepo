#!/usr/bin/env bash
# codex-lane-liveness.sh — did the Codex lane's dispatched runs actually RUN?
#
# *Agent definition locations* resolves Codex cadence and its dispatch marker from an automation's
# `rrule` and `last_run_at`. Neither observes the turn. When every dispatched run dies seconds after
# starting, the scheduler still dispatches on time, so `last_run_at` advances and `next_run_at` stays
# correct — and the prescribed check reports a healthy lane while that lane produces nothing at all.
#
# Measured 2026-08-17 on the local scheduler store: 32 consecutive dead dispatches over ~29h across
# BOTH Codex automations (3 `agent-improver`, 29 `daily-ai-engineer`), entirely undetected. The prior
# fortnight's healthy `agent-improver` runs ran 768-24,428s and each wrote an inbox item, against
# 4-second stubs that wrote none. See monorepo#2885.
#
# Two pre-existing signals independently fail to catch this, which is why a third is needed:
#   - `notification_policy = "failed_runs_only"` never fires: the scheduler records these runs
#     PENDING_REVIEW, the SAME status healthy runs carry. Status cannot discriminate.
#   - `last_run_at` records that a dispatch STARTED, never that it ran.
#
# READ-ONLY, and deliberately NARROW in what it reads. From the store it selects run timings, a computed
# inbox-presence FLAG, and the thread id that locates a run's outcome record — never `last_error`,
# `inbox_summary`, `thread_title`, or any archived
# message. The cause of a stall is frequently private runtime state (billing, credentials, account
# posture); this check is about the deployment being BLIND, so it must stay generic across causes and
# must not be able to carry such state into a repository artifact or a run report.
#
# Usage: codex-lane-liveness.sh [--store PATH] [--sessions DIR] [--archived-sessions DIR]
#                              [--automation ID] [--grace-seconds N]
#                              [--stub-seconds N] [--preflight-seconds N] [--consecutive N]
#                              [--now-ms MS] [--quiet]
#        codex-lane-liveness.sh --resolve-store   (print the store a default run reads, or exit 2)
#
# Without --store, the store is the DECLARED one, `$CODEX_HOME/sqlite/codex.db` (monorepo#4787).
# The runtime moved its scheduler there from `codex-dev.db` on 2026-11-02, and the old default kept
# reading the abandoned file as an outage for six days. Another store beside it that recorded a
# later dispatch makes the declaration stale, and one whose dispatches cannot be read makes it
# ambiguous: both are UNKNOWN. Timestamps only ever refuse a store; they never choose one.
#
# Exit 0  every ACTIVE automation checked has a healthy run among its newest settled runs
#      1  NOT PRODUCING — some automation's scheduled run is overdue, its newest runs are ALL stubs,
#         or an account-scoped runtime refusal has not been cleared by a producing run
#      2  UNKNOWN — could not determine (no sqlite3, unreadable/absent store, unexpected schema,
#         an unusable automation id, or too little settled history to judge). A named automation
#         the scheduler does not hold ACTIVE is UNKNOWN too, and is named on a `NOT-SCHEDULED`
#         line: nothing is dispatching it, which differs from a run that could not be judged.
#
# Any OTHER non-zero status is an unexpected internal failure under `set -e` and also means UNKNOWN.
# Only 0 and 1 are verdicts. Exit 2 is deliberately NOT exit 0: "I could not check" and "the lane is
# alive" are different answers, and collapsing them is how a liveness check becomes decoration —
# which is precisely the failure this script exists to correct.
#
# A STUB needs BOTH discriminators: it ended inside the stub window AND wrote no inbox item. Inbox
# presence alone fires on a run that wrote nothing for a benign reason.
#
# PRE-FLIGHT STOPS (monorepo#3929). An inbox item is NOT proof of work: a run that stops at its
# start-up checks writes one saying so. From 2026-10-01 about 145 consecutive hourly runs each ended
# in 145-458 s with such a notice, and this check read every one as producing for six days. The
# notice is content the run chooses, so it is not the signal. The historical duration series had
# 1,046 producing `daily-ai-engineer` runs, none inside 900 s (shortest 1,384 s). That series remains
# comparable through `--preflight-seconds` (default 600) and the reported short-window count, but it
# cannot establish that a later short audit did no work (monorepo#4208). Without a runtime refusal,
# an all-short window is UNKNOWN, never healthy or a known outage. A normal completion or inbox
# notice alone does not establish useful delivery either. GitHub writes under the shared account
# cannot be attributed to one scheduled run, so they cannot clear this unknown.
#
# But a window that is not all short is NOT thereby healthy, and reading it so was a fail-open: a run
# that wrote no inbox item yet outlasted the pre-flight window died PART WAY, and this store cannot tell that
# apart from a long run that never wrote one. That third class is exit 2, never exit 0
# (monorepo#3287). So the window has three outcomes, not two: every run a stub or an uncleared
# account-scoped refusal is exit 1, an unproven window is exit 2, and a run that outlasted the pre-flight window AND wrote an inbox item
# makes the window exit 0.
#
# CAUSE CLASS (monorepo#2908). A NOT-PRODUCING verdict names a bounded cause class taken from the
# runtime's own per-turn outcome record: the `codex_error_info` classifier of the stub's rollout under
# `--sessions` (default: the `sessions` directory beside the store's parent). ONLY that classifier is
# read, and it is mapped to a fixed class — `quota/billing` for `usage_limit_exceeded`, `unknown` for
# anything else, a missing record, or an unusable thread id. The operator-facing text beside it
# carries reset times and account detail, so it is never selected and never printed.
#
# ARCHIVED RECORDS (monorepo#3950). The runtime MOVES a run's rollout out of the dated `sessions` tree
# into a flat archive folder once the run is archived, and almost every scheduled run is archived
# within hours. Measured 2026-10-07: of the newest 30 archived scheduled runs, 0 rollouts were under
# `sessions` and 30 in the archive, so the cause read `unknown` for every stop older than a few hours
# and a quota stop was no longer applied account-wide. So the rollout is looked up under `--sessions`
# first and then under `--archived-sessions` (default: `archived_sessions` beside the sessions
# directory). The same bounded classifier is read from either place, and nothing else.
#
# ACCOUNT SCOPE. A `quota/billing` refusal is per ACCOUNT, and every automation in this store shares
# one. Measured 2026-09-15: `daily-ai-engineer` showed 12 consecutive refusals while `agent-improver`
# read OK, because the older of its two newest settled runs was still healthy — its own newest run was
# the same 3-second refusal. So when ANY active automation's newest settled run is such a refusal and
# no automation has produced output since, every automation without a producing run after that
# refusal is NOT-PRODUCING, whichever automation the caller asked about. A producing run anywhere on
# the account after the refusal clears it. An unfindable cause never escalates: it leaves the
# per-automation verdict exactly as it was.

set -Eeuo pipefail

# Exit 1 is a VERDICT ("this lane is not producing"), so no internal failure may reach it. Under
# `set -e` the abort status is the failing command's, and 1 is the commonest — a failing `date` or a
# closed stdout would otherwise page an operator for a dead lane. Any unhandled error becomes 2.
# shellcheck disable=SC2154 # The trap body sets ec itself before it reads it.
trap 'ec=$?; [ "$ec" -eq 0 ] || exit 2' ERR

CODEX_ROOT="${CODEX_HOME:-$HOME/.codex}"
DECLARED_STORE="$CODEX_ROOT/sqlite/codex.db"
STORE=""
RESOLVE_ONLY=0
SESSIONS=""
ARCHIVED_SESSIONS=""
AUTOMATION=""
# Tracked separately from the value, because `--automation ""` is a REQUEST for one automation that
# happens to be empty, not an absent flag. Testing the value alone would silently widen that request
# to every ACTIVE automation — the opposite of what the caller asked for.
AUTOMATION_SET=0
GRACE_SECONDS=300
STUB_SECONDS=60
PREFLIGHT_SECONDS=600
CONSECUTIVE=2
NOW_MS=""
QUIET=0

RECOVERY="
  To resolve: an OVERDUE scheduled run means nothing is dispatching — confirm the runtime that owns
  the scheduler is running on the host. For STUB runs, confirm the lane's runs are reaching the model
  at all: a stub is a dispatch whose turn ended immediately, so look at the runtime's own run record
  rather than the scheduler's, whose view is healthy by construction there. Re-run this check once a
  run has settled."

usage() {
  # Print the whole leading comment header, so --help never truncates it when the header grows.
  awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$0"
}

die_unknown() {
  printf 'codex-lane-liveness: UNKNOWN — %s\n' "$1" >&2
  printf '%s\n' "$RECOVERY" >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
  --help | -h)
    usage
    exit 0
    ;;
  --store)
    [ "$#" -ge 2 ] || die_unknown "--store needs a value"
    [ -n "$2" ] || die_unknown "--store needs a non-empty value"
    STORE="$2"
    shift 2
    ;;
  --resolve-store)
    RESOLVE_ONLY=1
    shift
    ;;
  --sessions)
    [ "$#" -ge 2 ] || die_unknown "--sessions needs a value"
    SESSIONS="$2"
    shift 2
    ;;
  --archived-sessions)
    [ "$#" -ge 2 ] || die_unknown "--archived-sessions needs a value"
    ARCHIVED_SESSIONS="$2"
    shift 2
    ;;
  --automation)
    [ "$#" -ge 2 ] || die_unknown "--automation needs a value"
    AUTOMATION="$2"
    AUTOMATION_SET=1
    shift 2
    ;;
  --grace-seconds)
    [ "$#" -ge 2 ] || die_unknown "--grace-seconds needs a value"
    GRACE_SECONDS="$2"
    shift 2
    ;;
  --stub-seconds)
    [ "$#" -ge 2 ] || die_unknown "--stub-seconds needs a value"
    STUB_SECONDS="$2"
    shift 2
    ;;
  --preflight-seconds)
    [ "$#" -ge 2 ] || die_unknown "--preflight-seconds needs a value"
    PREFLIGHT_SECONDS="$2"
    shift 2
    ;;
  --consecutive)
    [ "$#" -ge 2 ] || die_unknown "--consecutive needs a value"
    CONSECUTIVE="$2"
    shift 2
    ;;
  --now-ms)
    [ "$#" -ge 2 ] || die_unknown "--now-ms needs a value"
    NOW_MS="$2"
    shift 2
    ;;
  --quiet)
    QUIET=1
    shift
    ;;
  *) die_unknown "unrecognised argument: $1" ;;
  esac
done

# Every numeric knob is validated before use. An unvalidated value would otherwise reach arithmetic
# and either abort under `set -e` (reported as an internal failure) or, worse, silently widen the
# stub window until the check cannot fire.
for pair in "GRACE_SECONDS:$GRACE_SECONDS" "STUB_SECONDS:$STUB_SECONDS" \
  "PREFLIGHT_SECONDS:$PREFLIGHT_SECONDS" "CONSECUTIVE:$CONSECUTIVE"; do
  name=${pair%%:*}
  val=${pair#*:}
  case "$val" in
  '' | *[!0-9]*) die_unknown "$name must be a non-negative integer, got: $val" ;;
  esac
done
# All three carry a floor of 1, because 0 defeats the invariant each one exists to hold:
# --grace-seconds 0 makes settled_before == now, so an in-flight run is classified — the exact trap
# the settled-window filter exists to close; --stub-seconds 0 makes the stub window unreachable, so
# the check could only ever return 0 or 2 and never its actual verdict.
[ "$CONSECUTIVE" -ge 1 ] || die_unknown "--consecutive must be at least 1"
[ "$GRACE_SECONDS" -ge 1 ] || die_unknown "--grace-seconds must be at least 1"
[ "$STUB_SECONDS" -ge 1 ] || die_unknown "--stub-seconds must be at least 1"
# A pre-flight window shorter than the stub window would let a stub escape the wider class it belongs
# to, so the two verdict branches below could disagree about the same run.
[ "$PREFLIGHT_SECONDS" -ge "$STUB_SECONDS" ] || die_unknown "--preflight-seconds must be at least --stub-seconds"

if [ -n "$NOW_MS" ]; then
  case "$NOW_MS" in
  '' | *[!0-9]*) die_unknown "--now-ms must be a non-negative integer, got: $NOW_MS" ;;
  esac
else
  NOW_MS=$(($(date +%s) * 1000))
fi

command -v sqlite3 >/dev/null 2>&1 || die_unknown "sqlite3 is not available"

# store_ro <path> <sql> — one read-only query with the same pinned output knobs as `sq` below.
store_ro() {
  sqlite3 -batch -init /dev/null -noheader -list -separator '|' \
    "file:${1}?mode=ro" "$2" 2>/dev/null || return 1
}

# store_marker <path> — the newest dispatch the store recorded, in epoch ms (0 when it recorded
# none). Prints nothing and returns 1 when the store cannot be read as a scheduler store.
store_marker() {
  local has_runs marker
  has_runs=$(store_ro "$1" "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'automation_runs';") || return 1
  if [ "$has_runs" = 1 ]; then
    marker=$(store_ro "$1" "SELECT MAX(COALESCE((SELECT MAX(last_run_at) FROM automations), 0), COALESCE((SELECT MAX(created_at) FROM automation_runs), 0));") || return 1
  else
    marker=$(store_ro "$1" "SELECT COALESCE(MAX(last_run_at), 0) FROM automations;") || return 1
  fi
  case "$marker" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s' "$marker"
}

# resolve_store — the declared store, verified against every other scheduler store beside it.
resolve_store() {
  local declared_marker other has_automations other_marker
  [ -f "$DECLARED_STORE" ] || die_unknown "declared scheduler store not found: $DECLARED_STORE"
  [ -r "$DECLARED_STORE" ] || die_unknown "declared scheduler store is not readable: $DECLARED_STORE"
  declared_marker=$(store_marker "$DECLARED_STORE") ||
    die_unknown "declared scheduler store could not be read as a scheduler store: $DECLARED_STORE"
  for other in "${DECLARED_STORE%/*}"/*.db; do
    [ -e "$other" ] || continue
    [ "$other" != "$DECLARED_STORE" ] || continue
    has_automations=$(store_ro "$other" "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'automations';") ||
      die_unknown "another store beside the declared one could not be read, so the declaration is ambiguous: $other"
    [ "$has_automations" = 1 ] || continue
    other_marker=$(store_marker "$other") ||
      die_unknown "another scheduler store's dispatches could not be read, so the declaration is ambiguous: $other"
    [ "$other_marker" -le "$declared_marker" ] ||
      die_unknown "declared scheduler store is stale: $other recorded a later dispatch, so the runtime may have moved its scheduler; update the declared store"
  done
  STORE="$DECLARED_STORE"
}

[ -n "$STORE" ] || resolve_store
if [ "$RESOLVE_ONLY" -eq 1 ]; then
  printf '%s\n' "$STORE"
  exit 0
fi
[ -f "$STORE" ] || die_unknown "scheduler store not found: $STORE"
[ -r "$STORE" ] || die_unknown "scheduler store is not readable: $STORE"

if [ -z "$SESSIONS" ]; then
  SESSIONS="$(dirname -- "$(dirname -- "$STORE")")/sessions"
fi
# Beside the sessions directory, not beside the store: a caller that names its own sessions root
# must not have its verdict depend on an archive that happens to exist next to the store.
if [ -z "$ARCHIVED_SESSIONS" ]; then
  ARCHIVED_SESSIONS="$(dirname -- "$SESSIONS")/archived_sessions"
fi

# cause_class <thread_id> — prints a BOUNDED class and always returns 0.
# The mapping is an exact match on purpose: a prefix-extended or reworded classifier is `unknown`,
# because only a recognised account-scoped value may escalate a verdict. Every lookup failure lands on
# `unknown` too, which leaves the per-automation verdict exactly as it would have been without this.
# `find -print -quit` rather than a pipe into `head`: under pipefail a SIGPIPE would discard the path.
cause_class() {
  local tid=$1 rec="" raw="" root
  case "$tid" in '' | *[!A-Za-z0-9-]*)
    printf 'unknown'
    return 0
    ;;
  esac
  if ! command -v jq >/dev/null 2>&1; then
    printf 'unknown'
    return 0
  fi
  # Active sessions first, then the archive the runtime moves a rollout into (monorepo#3950). A root
  # that does not exist is skipped, so a store holding only archived runs is still read.
  for root in "$SESSIONS" "$ARCHIVED_SESSIONS"; do
    [ -d "$root" ] || continue
    rec=$(find "$root" -type f -name "rollout-*-${tid}.jsonl" -print -quit 2>/dev/null) || rec=""
    [ -z "$rec" ] || break
  done
  if [ -n "$rec" ]; then
    raw=$(jq -r 'select(.payload?.type? == "task_complete") | .payload.error?.codex_error_info? // empty' \
      "$rec" 2>/dev/null) || raw=""
    raw=${raw##*$'\n'}
  fi
  case "$raw" in
  usage_limit_exceeded) printf 'quota/billing' ;;
  *) printf 'unknown' ;;
  esac
}

# Open read-only. The sibling lane may be mid-dispatch, and *Obligations* forbids a change that could
# break a sibling in flight; a read-only URI cannot create the -wal/-shm files a plain open would.
#
# Every output-affecting knob is PINNED and `~/.sqliterc` is refused with `-init /dev/null`. The CLI
# reads that file at startup, so a user or CI `.headers on` prepends a header row and `.mode column`
# removes the `|` separator entirely — either one makes the parse below silently mis-read every row
# as a non-stub, which reports a dead lane as healthy. Asserting column NAMES does not assert the
# WIRE FORMAT their values arrive in.
sq() {
  sqlite3 -batch -init /dev/null -noheader -list -separator '|' \
    "file:${STORE}?mode=ro" "$@" 2>/dev/null || return 1
}

sq 'SELECT 1;' >/dev/null || die_unknown "scheduler store could not be opened read-only: $STORE"

# Prove the wire format really is what the parse assumes, rather than trusting the flags took effect.
probe=$(sq "SELECT 1,2;") || die_unknown "scheduler store probe query failed"
[ "$probe" = "1|2" ] || die_unknown "unexpected sqlite3 output format (got '${probe}', want '1|2')"

# Schema is asserted, never assumed. A renamed column would otherwise make every comparison below
# return empty, and an empty result set reads exactly like "no stubs found" — a silent pass in the
# one case the check exists for.
for spec in "automations:id" "automations:status" "automation_runs:automation_id" \
  "automation_runs:status" "automation_runs:created_at" "automation_runs:updated_at" \
  "automation_runs:inbox_title" "automation_runs:thread_id"; do
  tbl=${spec%%:*}
  col=${spec#*:}
  have=$(sq "SELECT COUNT(*) FROM pragma_table_info('${tbl}') WHERE name='${col}';") ||
    die_unknown "could not read schema for ${tbl}"
  [ "${have:-0}" = "1" ] || die_unknown "unexpected schema: ${tbl}.${col} is missing"
done

if [ "$AUTOMATION_SET" -eq 1 ]; then
  [ -n "$AUTOMATION" ] || die_unknown "--automation must not be empty"
  case "$AUTOMATION" in
  *[!A-Za-z0-9._-]*) die_unknown "unusable automation id: $AUTOMATION" ;;
  esac
  # A named automation is held to the SAME ACTIVE filter the unfiltered branch applies. An inactive
  # automation does not dispatch, so its newest settled runs are old by definition and would classify
  # as a dead lane — reporting NOT-PRODUCING for something that is not supposed to be producing. That
  # is a false positive on the one verdict this check exists to make, so it fails closed to UNKNOWN.
  active=$(sq "SELECT COUNT(*) FROM automations WHERE id = '${AUTOMATION}' AND status = 'ACTIVE';") ||
    die_unknown "could not look up automation ${AUTOMATION}"
  if [ "${active:-0}" = "0" ]; then
    # Nothing is dispatching this automation. The call is still UNKNOWN, but the automation is named
    # on stdout, so a caller that judges a lane entry by entry (sibling-lane-watch.sh) can tell an
    # entry that is switched off or not created yet from a run that could not be judged. Without
    # that, a lane whose second entry does not exist yet could never be called down
    # (monorepo#4116).
    held=$(sq "SELECT COUNT(*) FROM automations WHERE id = '${AUTOMATION}';") ||
      die_unknown "could not look up automation ${AUTOMATION}"
    if [ "$QUIET" -eq 0 ]; then
      if [ "${held:-0}" = "0" ]; then
        printf '  NOT-SCHEDULED  %s — the scheduler holds no automation with this id (not created yet, or removed)\n' "$AUTOMATION"
      else
        printf '  NOT-SCHEDULED  %s — the scheduler holds this automation, and it is not ACTIVE\n' "$AUTOMATION"
      fi
    fi
  fi
  [ "${active:-0}" = "1" ] || die_unknown "automation ${AUTOMATION} is not an ACTIVE automation in $STORE"
  ids=$AUTOMATION
else
  ids=$(sq "SELECT id FROM automations WHERE status='ACTIVE' ORDER BY id;") ||
    die_unknown "could not enumerate automations"
fi

[ -n "$ids" ] || die_unknown "no ACTIVE automations found in $STORE"

# `next_run_at` is what reveals a scheduler that has STOPPED dispatching (monorepo#3333). It is
# asserted like every other dependency: a renamed column would make the lookup below return empty for
# every automation, and that must reach UNKNOWN by diagnosis rather than by accident.
have=$(sq "SELECT COUNT(*) FROM pragma_table_info('automations') WHERE name='next_run_at';") ||
  die_unknown "could not read schema for automations"
[ "${have:-0}" = "1" ] || die_unknown "unexpected schema: automations.next_run_at is missing"

settled_before=$((NOW_MS - GRACE_SECONDS * 1000))

# Account-scope pre-pass over EVERY active automation, whatever --automation named: the Improver's
# cross-read asks about one automation, and the refusal that decides its verdict may sit on another.
# acct_ms is the newest account-scoped refusal that is some automation's newest settled run. A skipped
# row here only fails to ESCALATE, so it cannot turn a verdict healthy; the main loop still reports it.
acct_ms=0
acct_src=""
preflight_ms=$((PREFLIGHT_SECONDS * 1000))
all_ids=$(sq "SELECT id FROM automations WHERE status='ACTIVE' ORDER BY id;") ||
  die_unknown "could not enumerate automations"
while IFS= read -r aid; do
  case "$aid" in '' | *[!A-Za-z0-9._-]*) continue ;; esac
  newest=$(sq "SELECT updated_at, (updated_at - created_at),
                      CASE WHEN inbox_title IS NULL OR trim(inbox_title) = '' THEN 1 ELSE 0 END,
                      COALESCE(thread_id, '')
               FROM automation_runs
               WHERE automation_id = '${aid}'
                 AND status != 'IN_PROGRESS'
                 AND updated_at <= ${settled_before}
               ORDER BY updated_at DESC
               LIMIT 1;") || die_unknown "could not read runs for ${aid}"
  IFS='|' read -r n_settled n_dur n_noinbox n_tid <<EOF
$newest
EOF
  case "$n_settled" in '' | *[!0-9]*) continue ;; esac
  case "$n_dur" in '' | *[!0-9]*) continue ;; esac
  # The refusal is proven by the cause class, not by the inbox flag, and it need not be a 60-second
  # stub: a run refused part way through its start-up checks ends inside the pre-flight window too.
  case "$n_noinbox" in 0 | 1) : ;; *) continue ;; esac
  [ "$n_dur" -le "$preflight_ms" ] || continue
  [ "$(cause_class "$n_tid")" = "quota/billing" ] || continue
  if [ "$n_settled" -gt "$acct_ms" ]; then
    acct_ms=$n_settled
    acct_src=$aid
  fi
done <<EOF
$all_ids
EOF

# A producing run ANYWHERE on the account after that refusal means the account has cleared.
if [ "$acct_ms" -gt 0 ]; then
  produced_since=$(sq "SELECT COUNT(*) FROM automation_runs r JOIN automations a ON a.id = r.automation_id
                       WHERE a.status = 'ACTIVE'
                         AND r.status != 'IN_PROGRESS'
                         AND r.updated_at <= ${settled_before}
                         AND r.inbox_title IS NOT NULL AND trim(r.inbox_title) != ''
                         AND (r.updated_at - r.created_at) > ${preflight_ms}
                         AND r.updated_at > ${acct_ms};") ||
    die_unknown "could not read account-wide production"
  case "$produced_since" in '' | *[!0-9]*) die_unknown "unparsable account-wide production count" ;; esac
  if [ "$produced_since" -gt 0 ]; then
    acct_ms=0
    acct_src=""
  fi
fi
# Tracked as two independent flags rather than one severity counter. A counter invites the ordering
# bug this had on its first run: a later unjudgeable lane overwrote an already-detected dead lane,
# downgrading a real verdict to UNKNOWN purely because of the order automations were enumerated in.
any_dead=0
any_unknown=0
report=""

while IFS= read -r id; do
  # A blank id is recorded, never silently skipped. SQLite permits NULL in a TEXT PRIMARY KEY, so an
  # ACTIVE automation can enumerate as an empty line — and if that were the dead lane, a bare
  # `continue` would exit 0 having examined nothing about it. This is the only skip in the file that
  # would otherwise leave no trace.
  if [ -z "$id" ]; then
    report="${report}  UNKNOWN  <blank automation id> — cannot judge
"
    any_unknown=1
    continue
  fi
  # The id came out of a local store rather than from this script, so it is validated before being
  # interpolated into SQL — the same discipline the contract applies to any value it did not construct.
  case "$id" in
  *[!A-Za-z0-9._-]*)
    report="${report}  UNKNOWN  ${id} — unusable automation id, skipped
"
    any_unknown=1
    continue
    ;;
  esac

  # A scheduler that has STOPPED dispatching writes no new runs, so the newest settled runs below stay
  # the last healthy ones and would score OK for the whole outage (monorepo#3333: both automations
  # five hours past their slots, reading OK). The overdue slot is therefore judged FIRST, and it
  # outranks thin history, because a stopped scheduler is known without any run to classify. The
  # scheduler advances `next_run_at` when it dispatches, so a slot past the grace window means no
  # dispatch happened. A missing or non-numeric value cannot prove the scheduler is alive: UNKNOWN.
  next_run=$(sq "SELECT COALESCE(next_run_at, '') FROM automations WHERE id = '${id}' AND status = 'ACTIVE';") ||
    die_unknown "could not read the next run for ${id}"
  case "$next_run" in
  '' | *[!0-9]*)
    report="${report}  UNKNOWN  ${id} — no usable scheduled next run, cannot tell whether the scheduler is dispatching
"
    any_unknown=1
    continue
    ;;
  esac
  if [ "$next_run" -lt "$settled_before" ]; then
    report="${report}  NOT-PRODUCING  ${id} — scheduled run is $(((NOW_MS - next_run) / 60000)) min overdue with no dispatch, so the scheduler has stopped
"
    any_dead=1
    continue
  fi

  # Only SETTLED runs are classified. An in-flight run is short BECAUSE it is still running — most
  # acutely when the checking run inspects its own row — so classifying it would make the guard fire
  # on a healthy lane every time it ran. The grace boundary alone cannot establish terminality:
  # updated_at is not a heartbeat, so a long-running IN_PROGRESS row can age past it unchanged.
  # Status cannot distinguish a healthy terminal run from a terminal stub (both are PENDING_REVIEW),
  # but it does identify the active state that must never enter the classifier.
  # The duration is selected in RAW MILLISECONDS and compared in milliseconds. Dividing by 1000 here
  # truncates, so a run lasting `STUB_SECONDS * 1000 + 999` ms would report as exactly STUB_SECONDS
  # and be counted a stub — a run that is genuinely over the threshold classified as under it, which
  # is the direction that produces a false NOT-PRODUCING on a healthy lane.
  rows=$(sq "SELECT (updated_at - created_at) AS dur_ms,
                    CASE WHEN inbox_title IS NULL OR trim(inbox_title) = '' THEN 1 ELSE 0 END AS no_inbox,
                    COALESCE(thread_id, '') AS tid
             FROM automation_runs
             WHERE automation_id = '${id}'
               AND status != 'IN_PROGRESS'
               AND updated_at <= ${settled_before}
             ORDER BY updated_at DESC
             LIMIT ${CONSECUTIVE};") || die_unknown "could not read runs for ${id}"

  n=0
  stubs=0
  short=0
  indeterminate=0
  indet_ms=-1
  maxdur_ms=-1
  malformed=0
  stub_ms=$((STUB_SECONDS * 1000))
  newest_tid=""
  while IFS='|' read -r dur_ms no_inbox tid; do
    [ -n "$dur_ms" ] || continue
    n=$((n + 1))
    # BOTH fields are validated. An unparsable value must never fall through to the healthy verdict:
    # `no_inbox` in particular is compared against the literal 1, so without this check every
    # unexpected value (empty, NULL, a header token, a shifted column) would read as "produced an
    # inbox item" and therefore as NOT a stub — making the default for "I could not parse this" the
    # answer that exits 0. A NEGATIVE duration (updated_at before created_at) is corrupt timing data,
    # not a long run, so it is malformed too: accepting it would have made it a non-stub and fed the
    # healthy verdict, which is the same fall-through this validation exists to prevent.
    case "$dur_ms" in '' | *[!0-9]*)
      malformed=1
      break
      ;;
    esac
    case "$no_inbox" in
    0 | 1) : ;;
    *)
      malformed=1
      break
      ;;
    esac
    # An `[ ... ] && x=y` here would return non-zero whenever the test is false and abort the loop
    # under `set -e`, so the assignment is written as a full conditional.
    if [ "$n" -eq 1 ]; then newest_tid=$tid; fi
    if [ "$dur_ms" -gt "$maxdur_ms" ]; then maxdur_ms=$dur_ms; fi
    # Preserve the duration count independently of the verdict. Neither a short duration nor an
    # inbox notice establishes whether useful work happened (#3929, #4208).
    if [ "$dur_ms" -le "$preflight_ms" ]; then short=$((short + 1)); fi
    # A run that wrote no inbox item produced no recorded output. The DURATION only says how it got
    # there: inside the stub window it died at dispatch, which is the diagnosable signature the
    # NOT-PRODUCING verdict is built on; beyond it the run died or hung PART WAY, and this store
    # cannot tell that apart from a long run that simply never wrote an inbox item. Counting the
    # second case as a non-stub — which a single conjunctive test does — is what let a lane whose
    # newest settled run had died to an account-scoped cause report OK (monorepo#3287). It is
    # counted separately rather than folded into `stubs` because the two support different
    # verdicts: a stub proves the lane is dead, an inbox-less long run only proves it is unproven.
    if [ "$no_inbox" = "1" ]; then
      if [ "$dur_ms" -le "$stub_ms" ]; then
        stubs=$((stubs + 1))
      elif [ "$dur_ms" -gt "$preflight_ms" ]; then
        # The all-short case is judged separately. Keep the existing mixed-window rule: an older
        # short run does not erase a producing run, unless an uncleared runtime refusal proves it.
        indeterminate=$((indeterminate + 1))
        if [ "$dur_ms" -gt "$indet_ms" ]; then indet_ms=$dur_ms; fi
      fi
    fi
  done <<EOF
$rows
EOF

  # This automation's newest PRODUCING run, needed only while an account-scoped refusal is live.
  own_prod=0
  if [ "$acct_ms" -gt 0 ]; then
    own_prod=$(sq "SELECT COALESCE(MAX(updated_at), 0) FROM automation_runs
                   WHERE automation_id = '${id}'
                     AND status != 'IN_PROGRESS'
                     AND updated_at <= ${settled_before}
                     AND inbox_title IS NOT NULL AND trim(inbox_title) != ''
                     AND (updated_at - created_at) > ${preflight_ms};") ||
      die_unknown "could not read production for ${id}"
    case "$own_prod" in '' | *[!0-9]*) die_unknown "unparsable production time for ${id}" ;; esac
  fi

  if [ "$malformed" -eq 1 ]; then
    report="${report}  UNKNOWN  ${id} — unparsable run row, cannot judge
"
    any_unknown=1
  elif [ "$n" -lt "$CONSECUTIVE" ]; then
    report="${report}  UNKNOWN  ${id} — only ${n} settled run(s), need ${CONSECUTIVE} to judge
"
    any_unknown=1
  elif [ "$stubs" -eq "$n" ]; then
    report="${report}  NOT-PRODUCING  ${id} — newest ${n} settled runs all ended within ${STUB_SECONDS}s with no inbox item (cause=$(cause_class "$newest_tid"))
"
    any_dead=1
  elif [ "$acct_ms" -gt 0 ] && [ "$own_prod" -lt "$acct_ms" ]; then
    # Ordered BEFORE the unproven and OK branches: a live account-scoped refusal is proof, and a healthy
    # older run in the window is exactly the evidence that refusal has already superseded.
    report="${report}  NOT-PRODUCING  ${id} — no run has produced output since an account-scoped refusal (cause=quota/billing) on ${acct_src}
"
    any_dead=1
  elif [ "$short" -eq "$n" ]; then
    # A real stub and an uncleared runtime refusal still outrank missing evidence. Duration alone
    # cannot distinguish a successful short audit from a pre-flight stop, so certify neither.
    report="${report}  UNKNOWN  ${id} — short-window=${short}/${n} within ${PREFLIGHT_SECONDS}s; duration and inbox notices do not establish work or a pre-flight stop
"
    any_unknown=1
  elif [ "$indeterminate" -gt 0 ]; then
    # Ordered AFTER the all-stubs branch on purpose: a proven dead lane is actionable now, so it
    # outranks an unjudgeable one — the same precedence the Claude-side check applies between its
    # own exit 1 and exit 2. UNKNOWN is never read as producing, so this fails closed.
    report="${report}  UNKNOWN  ${id} — ${indeterminate} of ${n} newest settled runs wrote no inbox item despite outlasting the ${PREFLIGHT_SECONDS}s pre-flight window (longest ${indet_ms}ms), so production is unproven
"
    any_unknown=1
  else
    # Reported in MILLISECONDS, matching the comparison. Dividing back to whole seconds here would
    # make a run just over the threshold print as exactly STUB_SECONDS beside a `stub<=${STUB_SECONDS}s`
    # header — a correct OK verdict that reads as a contradiction, in a diagnostic whose only job is to
    # be believed.
    report="${report}  OK  ${id} — ${stubs}/${n} newest settled runs are stubs, longest ${maxdur_ms}ms
"
  fi
done <<EOF
$ids
EOF

if [ "$QUIET" -eq 0 ]; then
  printf 'codex-lane-liveness: store=%s grace=%ss stub<=%ss window=%s runs\n' \
    "$STORE" "$GRACE_SECONDS" "$STUB_SECONDS" "$CONSECUTIVE"
  printf '%s' "$report"
fi

# A detected dead lane OUTRANKS an unjudgeable one: exit 1 is actionable now, and letting an UNKNOWN
# elsewhere mask it would hide the very condition this check exists to surface.
if [ "$any_dead" -eq 1 ]; then
  printf 'codex-lane-liveness: NOT PRODUCING — a dispatched lane is not doing work.\n' >&2
  printf '%s\n' "$RECOVERY" >&2
  exit 1
fi
if [ "$any_unknown" -eq 1 ]; then
  printf 'codex-lane-liveness: UNKNOWN — at least one lane could not be judged.\n' >&2
  exit 2
fi
exit 0
