#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/scripts/contract-text.sh .github/workflows/ci.yaml
# test-inputs: AGENTS.md
# codex-lane-liveness.test.sh — RED/GREEN coverage for the Codex lane liveness check.
#
# The check exists because a dead lane looked healthy. So the assertions that matter most are the
# ones proving it does NOT fire on a healthy lane: a guard that always fires is indistinguishable
# from decoration, and gets ignored exactly as the signals it replaces were.
#
# Fixtures are synthetic stores built to the real schema. Every case pins `--now-ms`, so no assertion
# depends on wall-clock time.

set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/codex-lane-liveness.sh"
[ -f "$SCRIPT" ] || { echo "FAIL: script not found at $SCRIPT" >&2; exit 1; }

# A green exit that ran no assertions is the very anti-pattern the script under test exists to fix,
# so CI may not take it. A developer machine can opt in explicitly; CI cannot opt in by accident.
if ! command -v sqlite3 >/dev/null 2>&1; then
  if [ "${ALLOW_SKIP:-0}" = "1" ]; then
    echo "SKIP: sqlite3 unavailable (ALLOW_SKIP=1)" >&2; exit 0
  fi
  echo "FAIL: sqlite3 is required to run this suite (set ALLOW_SKIP=1 to skip locally)" >&2; exit 1
fi

TMP=$(mktemp -d)
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$TMP"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "codex-lane-liveness.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT

NOW_MS=1000000000000        # fixed "now" for every case
GRACE_MS=300000            # default --grace-seconds 300

fails=0
asserts=0

note_fail() { echo "FAIL: $1" >&2; fails=$(( fails + 1 )); }

# Build a store with the real schema. Only the columns the script reads are required to match; the
# extras are present so a fixture cannot accidentally pass by being simpler than reality.
mkstore() {
  local db=$1
  sqlite3 "$db" "
    CREATE TABLE automations (
      id TEXT PRIMARY KEY, status TEXT NOT NULL, rrule TEXT,
      next_run_at INTEGER, last_run_at INTEGER, updated_at INTEGER);
    CREATE TABLE automation_runs (
      thread_id TEXT PRIMARY KEY, automation_id TEXT NOT NULL, status TEXT NOT NULL,
      thread_title TEXT, inbox_title TEXT, inbox_summary TEXT, last_error TEXT,
      created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
  "
}

# add_automation <db> <id> <status> [next_run_at_ms]
# The default next run is an hour in the future: a healthy scheduler always holds a slot ahead of now.
add_automation() {
  local next=${4:-$(( NOW_MS + 3600000 ))}
  sqlite3 "$1" "INSERT INTO automations (id,status,rrule,next_run_at,last_run_at,updated_at)
                VALUES ('$2','$3','RRULE:FREQ=DAILY',$next,$NOW_MS,$NOW_MS);"
}

# `thread_id` is the PRIMARY KEY, so its uniqueness has to be guaranteed rather than likely. A
# `$RANDOM` component can repeat, which would make two runs sharing an automation/ago/duration
# collide and abort the whole fixture under `set -e` — a flake with no relation to what is being
# tested. A monotonic counter also keeps every id reproducible, which the header's "no assertion
# depends on a non-pinned input" property requires.
run_seq=0

# add_run <db> <automation> <ended_ms_ago> <duration_s> <inbox:yes|no>
add_run() {
  local db=$1 auto=$2 ago=$3 dur=$4 inbox=$5 status=${6:-PENDING_REVIEW}
  add_run_ms "$db" "$auto" "$ago" "$(( dur * 1000 ))" "$inbox" "$status"
}

# add_run_ms <db> <automation> <ended_ms_ago> <duration_MS> <inbox:yes|no> [status]
# Millisecond-precision variant, so a fixture can sit just above a whole-second stub threshold.
add_run_ms() {
  local db=$1 auto=$2 ago=$3 dur_ms=$4 inbox=$5 status=${6:-PENDING_REVIEW}
  local ended=$(( NOW_MS - ago )) created
  created=$(( ended - dur_ms ))
  run_seq=$(( run_seq + 1 ))
  local title
  case "$inbox" in
    yes)   title="'an inbox item'" ;;
    empty) title="''" ;;            # present but blank — the trim() branch
    blank) title="'   '" ;;         # spaces only — also the trim() branch
    *)     title=NULL ;;
  esac
  sqlite3 "$db" "INSERT INTO automation_runs
    (thread_id,automation_id,status,thread_title,inbox_title,inbox_summary,last_error,created_at,updated_at)
    VALUES ('t-$auto-$run_seq-$ago-$dur_ms','$auto','$status','Run',$title,'sum','PRIVATE-ERROR-PAYLOAD',$created,$ended);"
}

run_check() {
  set +e
  # Every case names a sessions root inside the fixture directory, so no verdict can depend on
  # outcome records that happen to exist beside the temporary directory on the invoking machine.
  OUT=$(bash "$SCRIPT" --store "$1" --sessions "$TMP/sessions" --now-ms "$NOW_MS" "${@:2}" 2>&1)
  RC=$?
  set -e
}

expect_rc() {
  asserts=$(( asserts + 1 ))
  if [ "$RC" != "$1" ]; then
    note_fail "$2 (expected exit $1, got $RC)
--- output ---
$OUT"
  fi
}

expect_out() {
  asserts=$(( asserts + 1 ))
  case "$OUT" in
    *"$1"*) : ;;
    *) note_fail "$2 (expected output to contain: $1)
--- output ---
$OUT" ;;
  esac
}

# The negative counterpart. An exit code says which verdict was reached but not which one was
# AVOIDED, and the two failure directions here are not interchangeable: reporting an unproven run as
# a proven dead lane is a different defect from reporting it as healthy.
expect_out_not() {
  asserts=$(( asserts + 1 ))
  case "$OUT" in
    *"$1"*) note_fail "$2 (expected output NOT to contain: $1)
--- output ---
$OUT" ;;
    *) : ;;
  esac
}

# --- 1. a healthy lane must NOT fire -----------------------------------------------------------
db=$TMP/healthy.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
run_check "$db"
expect_rc 0 "healthy lane must exit 0"
expect_out "OK" "healthy lane must report OK"

# --- 2. an all-stub lane must fire -------------------------------------------------------------
db=$TMP/dead.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 no
run_check "$db"
expect_rc 1 "all-stub lane must exit 1"
expect_out "NOT-PRODUCING" "all-stub lane must report NOT-PRODUCING"

# --- 3. THE fail-open trap: an in-flight run must not be classified -----------------------------
# The newest run is short because it is still running — the case where a run inspects its own row.
# Classifying it would fire on a healthy lane on every single invocation.
# The window must be filled ENTIRELY with unsettled runs, or the fixture cannot flip: one in-flight
# stub paired with a settled healthy run yields "not all stubs" whether or not the filter exists, so
# the assertion would pass vacuously. Two unsettled stubs make the filter the only thing deciding.
db=$TMP/inflight.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a 0     3 no                               # in flight, ends "now"
add_run "$db" lane-a 60000 4 no                               # ended 60s ago, still inside the grace
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
run_check "$db"
expect_rc 0 "an in-flight short run must not be classified as a stub"

# --- 3b. stale updated_at does not make an active run terminal ----------------------------------
# `updated_at` is not a heartbeat. A long-running turn can retain a timestamp older than the grace
# boundary while its row remains IN_PROGRESS. If that active row enters the two-run window beside a
# real terminal stub, both look short and inbox-less even though the older terminal run was healthy.
db=$TMP/stale-active.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  3 no IN_PROGRESS
add_run "$db" lane-a $(( GRACE_MS + 120000 )) 4 no
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 900 yes
run_check "$db"
expect_rc 0 "an IN_PROGRESS row must not be classified after its updated_at ages past grace"
expect_out "OK" "terminal history containing a healthy run must remain OK"

# --- 4. a short inbox notice proves neither work nor an outage (#3929, #4208) --------------------
# The historical 145-run duration series stays comparable, but neither that duration nor the
# notice is an authoritative runtime refusal. The missing corroboration must remain UNKNOWN.
db=$TMP/fastnotice.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 yes           # fast, and wrote an inbox item
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 yes
run_check "$db"
expect_rc 2 "fast runs with inbox items need corroboration, not a duration-only outage"
expect_out "short-window=2/2" "the historical short-run count must remain visible"
expect_out_not "OK  lane-a" "an inbox item must not certify a run that ended at start-up"

# --- 4b. the historical short-duration shape, without corroborating runtime refusals -------------
# Durations are the measured ones from 2026-10-03..07 (145-458 s).
db=$TMP/preflight-live.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))   284 yes
add_run "$db" lane-a $(( GRACE_MS + 3660000 )) 458 yes
add_run "$db" lane-a $(( GRACE_MS + 7260000 )) 145 yes
run_check "$db" --consecutive 3
expect_rc 2 "the historical short-duration shape alone cannot prove a pre-flight stop"
expect_out "UNKNOWN  lane-a" "an uncorroborated short window must name the lane"
expect_out "short-window=3/3" "keep the historical duration count separate from the verdict"
expect_out_not "NOT-PRODUCING" "a notice and duration do not establish an outage"

# --- 4c. one long working run in the window is still OK ------------------------------------------
# 6,437 s is the one working run measured on 2026-10-07, beside two short runs.
db=$TMP/preflight-oneworked.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))   284  yes
add_run "$db" lane-a $(( GRACE_MS + 3660000 )) 6437 yes
add_run "$db" lane-a $(( GRACE_MS + 7260000 )) 255  yes
run_check "$db" --consecutive 3
expect_rc 0 "one long working run in the window keeps the lane OK"
expect_out "OK  lane-a" "a working run must be reported OK"
expect_out_not "NOT-PRODUCING" "a single pre-flight stop beside a working run must not fire"

# --- 4d. the boundary is exact, in milliseconds --------------------------------------------------
db=$TMP/preflight-at.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run_ms "$db" lane-a $(( GRACE_MS + 60000 ))   600000 yes
add_run_ms "$db" lane-a $(( GRACE_MS + 3660000 )) 600000 yes
run_check "$db"
expect_rc 2 "a run exactly at the pre-flight window is short, without proving a stop"
db=$TMP/preflight-over.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run_ms "$db" lane-a $(( GRACE_MS + 60000 ))   600001 yes
add_run_ms "$db" lane-a $(( GRACE_MS + 3660000 )) 600001 yes
run_check "$db"
expect_rc 0 "a run 1 ms past the pre-flight window with an inbox item is producing"
# The window is a knob, and the verdict follows it.
run_check "$TMP/preflight-live.db" --consecutive 3 --preflight-seconds 100
expect_rc 0 "a narrower pre-flight window must stop counting longer runs as pre-flight stops"

# --- 4d2. a short run beside a producing run retains the existing mixed-window rule ---------------
# Without an explicit refusal, a short run does not erase the producing run in the same window.
db=$TMP/preflight-mixed.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))   200 no
add_run "$db" lane-a $(( GRACE_MS + 3660000 )) 900 yes
run_check "$db"
expect_rc 0 "a short run beside a producing run retains the mixed-window baseline"
expect_out_not "production is unproven" "the short run does not erase an observed producing run"

# --- 4e. the knob is validated like the others ---------------------------------------------------
run_check "$TMP/preflight-live.db" --preflight-seconds abc
expect_rc 2 "a non-numeric --preflight-seconds must be rejected"
expect_out "PREFLIGHT_SECONDS must be a non-negative integer" "the non-numeric refusal must come from the validation, not from a failed comparison"
run_check "$TMP/preflight-live.db" --preflight-seconds 30
expect_rc 2 "a pre-flight window shorter than the stub window must be rejected"
expect_out "at least --stub-seconds" "the refusal must name the constraint"

# --- 5. missing inbox alone is not a STUB, but it is not health either --------------------------
# A long run without an inbox item is not the dispatch-time death the NOT-PRODUCING verdict names,
# so it is still not a stub. It is not evidence of production either: this store cannot separate a
# run that died part way from one that worked and never wrote an inbox item. Reporting OK here is
# what let a lane whose newest settled run had died to an account-scoped cause read healthy
# (monorepo#3287), so the verdict is UNKNOWN -- which is never read as producing.
db=$TMP/longnoinbox.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 no          # long BUT no inbox item
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 no
run_check "$db"
expect_rc 2 "a long run with no inbox item is unproven, not healthy"
expect_out "production is unproven" "the unproven verdict must name why it could not judge"
expect_out_not "NOT-PRODUCING" "an unproven run must not be reported as a proven dead lane"

# --- 5b. THE LIVE SHAPE (monorepo#3287): newest run died part way, older one produced ------------
# Measured on 2026-09-08: the newest settled run of a twice-daily automation ran 46 minutes, wrote no
# inbox item and died to an account-scoped cause, while the run before it was healthy. The old
# conjunctive test scored this window OK, and the lane was only caught because a SECOND automation on
# the same account happened to show the stub signature. A lane must not depend on a sibling's cadence
# to be diagnosed, so this window is UNKNOWN on its own evidence.
db=$TMP/newestdied.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  2764 no         # newest: long, produced nothing
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 997  yes        # older:  healthy
run_check "$db"
expect_rc 2 "a healthy older run must not certify a newest run that produced nothing"
expect_out "1 of 2" "the verdict must say how many runs were unproven"

# --- 5c. the OK path is untouched: an inbox item is still proof of production --------------------
db=$TMP/stillok.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  2764 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 4    yes
run_check "$db"
expect_rc 0 "runs that wrote inbox items remain OK regardless of duration"

# --- 6. mixed window does not fire (requires ALL runs to be stubs) ------------------------------
db=$TMP/mixed.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 900 yes
run_check "$db"
expect_rc 0 "a window containing a healthy run must not fire"

# --- 7. too little settled history is UNKNOWN, never OK ----------------------------------------
db=$TMP/thin.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 )) 900 yes
run_check "$db"
expect_rc 2 "too little settled history must be UNKNOWN"
expect_out "UNKNOWN" "thin history must report UNKNOWN"

# --- 8. a paused automation is skipped ---------------------------------------------------------
db=$TMP/paused.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE; add_automation "$db" lane-b PAUSED
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
add_run "$db" lane-b $(( GRACE_MS + 60000 ))  4 no
add_run "$db" lane-b $(( GRACE_MS + 900000 )) 4 no
run_check "$db"
expect_rc 0 "a PAUSED automation must not be judged"

# --- 9. a real verdict outranks UNKNOWN --------------------------------------------------------
db=$TMP/both.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE; add_automation "$db" lane-b ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 4 no
add_run "$db" lane-b $(( GRACE_MS + 60000 ))  900 yes         # only one settled run => UNKNOWN
run_check "$db"
expect_rc 1 "a detected dead lane outranks an unjudgeable one"

# --- 10. absent / unreadable store is UNKNOWN --------------------------------------------------
run_check "$TMP/does-not-exist.db"
expect_rc 2 "absent store must be UNKNOWN"

# --- 11. unexpected schema is UNKNOWN, never a silent pass --------------------------------------
# A renamed column makes every comparison return empty, and an empty result set reads exactly like
# "no stubs found" — so schema drift must be caught explicitly.
db=$TMP/schema.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 4 no
sqlite3 "$db" "ALTER TABLE automation_runs RENAME COLUMN inbox_title TO inbox_heading;"
run_check "$db"
expect_rc 2 "a renamed column must be UNKNOWN, not a pass"
# Assert the CAUSE, not just the exit code. Without the schema check the query fails on the missing
# column and still exits 2, so an exit-code-only assertion cannot tell a diagnosed schema drift from
# an opaque query error — and would pass with the schema check removed entirely.
expect_out "unexpected schema" "schema drift must be diagnosed as such, not as an opaque read failure"

# The run status is what separates active rows from terminal history. A schema without that column
# cannot safely classify anything, even when every other field still permits the old query to run.
db=$TMP/status-schema.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
sqlite3 "$db" "ALTER TABLE automation_runs RENAME COLUMN status TO run_state;"
run_check "$db"
expect_rc 2 "a missing run status must be UNKNOWN, not a classification without terminality"
expect_out "automation_runs.status is missing" "run-status schema drift must name the missing dependency"

# --- 12. no ACTIVE automations is UNKNOWN ------------------------------------------------------
db=$TMP/none.db; mkstore "$db"; add_automation "$db" lane-b PAUSED
run_check "$db"
expect_rc 2 "a store with no ACTIVE automation must be UNKNOWN"

# --- 13. bad arguments are UNKNOWN -------------------------------------------------------------
db=$TMP/healthy.db
run_check "$db" --consecutive 0
expect_rc 2 "--consecutive 0 must be rejected"
run_check "$db" --stub-seconds abc
expect_rc 2 "a non-numeric --stub-seconds must be rejected"
run_check "$db" --automation 'lane-a; DROP TABLE automations'
expect_rc 2 "an unusable automation id must be rejected"
# A quote is the input that could actually escape a single-quoted SQL literal; the semicolon form
# above could not, so on its own it never exercised the case it is named for.
run_check "$db" --automation "x' OR '1'='1"
expect_rc 2 "a quote-bearing automation id must be rejected"
asserts=$(( asserts + 1 ))
sqlite3 "$db" "SELECT count(*) FROM automations;" >/dev/null 2>&1 \
  || note_fail "the automations table did not survive the injection attempts"

# --- 13b. a blank automation id is recorded, never silently skipped -----------------------------
# Paired with a VALID automation on purpose: a blank id on its own makes the whole enumeration empty
# and is caught by the earlier "no ACTIVE automations" guard, so it never reaches the loop branch
# this case exists to exercise.
db=$TMP/blankid.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
sqlite3 "$db" "INSERT INTO automations (id,status) VALUES ('','ACTIVE');"
run_check "$db"
expect_rc 2 "a blank automation id must be UNKNOWN, not an unexamined pass"
# Assert the CAUSE. A blank id also falls through to a zero-row query and thin-history UNKNOWN, so an
# exit-code-only assertion passes with the blank-id branch removed entirely.
expect_out "blank automation id" "a blank id must be reported as such, not as thin history"

# --- 13c. floors: a zero window would defeat the invariant it exists to hold --------------------
db=$TMP/healthy.db
run_check "$db" --grace-seconds 0
expect_rc 2 "--grace-seconds 0 must be rejected (it would classify in-flight runs)"
run_check "$db" --stub-seconds 0
expect_rc 2 "--stub-seconds 0 must be rejected (the stub window would be unreachable)"

# --- 13d. a blank-but-present inbox title still counts as no inbox item -------------------------
# Without this, deleting the `trim(inbox_title) = ''` branch leaves the whole suite green.
for variant in empty blank; do
  db=$TMP/inbox-$variant.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
  add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 "$variant"
  add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 "$variant"
  run_check "$db"
  expect_rc 1 "a '$variant' inbox title must count as no inbox item"
done

# --- 13e. the sqlite3 wire format is pinned, and the rc file refused ----------------------------
# Asserted structurally because the failure needs a hostile ~/.sqliterc, which a test must not write
# into the invoking user's home. `.headers on` or a non-list mode would make every row mis-parse as
# a non-stub — a dead lane reported healthy — so silent removal of these flags must fail the suite.
for flag in '-init /dev/null' '-noheader' '-list' "-separator '|'"; do
  asserts=$(( asserts + 1 ))
  grep -qF -- "$flag" "$SCRIPT" || note_fail "sqlite3 invocation must pin $flag"
done
asserts=$(( asserts + 1 ))
grep -qF "want '1|2'" "$SCRIPT" || note_fail "the script must probe the actual sqlite3 output format"

# --- 13f. an internal failure must not be able to reach exit 1 ----------------------------------
# Exit 1 is a verdict. Under `set -e` the abort status is the failing command's, and 1 is the
# commonest, so without the ERR trap a failing `date` would be indistinguishable from a dead lane.
asserts=$(( asserts + 1 ))
grep -qE 'trap .*(exit 2).* ERR' "$SCRIPT" || note_fail "an ERR trap must map internal failures to UNKNOWN"
asserts=$(( asserts + 1 ))
grep -qE '^set -[A-Za-z]*E' "$SCRIPT" || note_fail "set -E is required for the ERR trap to propagate"

# --- 13g. the row parser must fail closed on an unparsable field --------------------------------
# Structural, and deliberately so: with the wire format pinned above, the SQL CASE can only ever
# yield 0 or 1, so no fixture can drive this branch. It is defence-in-depth for the case where the
# format pin itself fails — the direction that matters, because an unvalidated `no_inbox` defaults to
# "has an inbox item" and therefore to the healthy verdict. Asserting its presence is what stops it
# being removed as dead code, which is exactly how a fail-open gets reintroduced.
asserts=$(( asserts + 1 ))
tr '\n' ' ' < "$SCRIPT" | grep -E 'malformed=1[[:space:]]*;?[[:space:]]+break' >/dev/null ||
  note_fail "an unparsable run row must fail closed, not default to healthy"
asserts=$(( asserts + 1 ))
grep -qF 'unparsable run row' "$SCRIPT" || note_fail "a malformed window must be reported UNKNOWN"

# --- 14. PRIVACY: the check must never read a run's payload ------------------------------------
# The stall's cause is frequently private runtime state. This check is about the deployment being
# blind, so it must stay generic across causes and must not be able to carry such state outward.
# Asserted structurally against the script's own source, not against one run's output.
# Comment LINES are stripped first — the script's own header names these columns precisely to say it
# does not read them, and matching that prose would fail the check on the documentation of the
# property it is verifying. Whole lines are dropped rather than truncating at the first '#', because
# parameter expansions like ${pair#*:} would otherwise mangle real code into a false PASS.
# NOT a pipeline: `grep -Eq` exits at the first match, the upstream grep dies of SIGPIPE, and under
# `set -o pipefail` the pipeline reports THAT — so the assertion would report "clean" precisely when
# it matched. Reproduced 3/3 on a large input with an early match, which is the shape a growing
# script eventually reaches. A fail-open in the privacy assertion is the exact class this check exists
# to prevent, so it is written without a pipe.
# `\b` is a GNU extension, NOT POSIX ERE. On a grep without it the escape degrades to a literal 'b',
# the alternation stops matching anything, and this assertion passes unconditionally — a vacuous
# guard over a privacy property, on a suite that must run on both BSD and GNU. An explicit delimiter
# class is portable, and the positive control below is what proves the matcher is alive at all.
PAYLOAD_RE='(^|[^A-Za-z0-9_])(last_error|inbox_summary|thread_title|archived_[a-z_]*)([^A-Za-z0-9_]|$)'

asserts=$(( asserts + 1 ))
if ! grep -Eq "$PAYLOAD_RE" <<<'SELECT last_error FROM automation_runs;'; then
  note_fail "the privacy matcher is broken — it does not match a known payload reference"
fi

asserts=$(( asserts + 1 ))
noncomment=$(grep -vE '^[[:space:]]*#' "$SCRIPT" || true)
# `archived_sessions` is the name of the runtime's archive DIRECTORY (monorepo#3950), not a store
# column, and the script must name it to find a moved rollout. Only that exact path segment is set
# aside; the controls below prove every real `archived_*` column is still caught afterwards.
strip_archive_dir() { printf '%s' "${1//\/archived_sessions\"/\"}"; }
noncomment=$(strip_archive_dir "$noncomment")
for col in archived_user_message archived_assistant_message archived_reason archived_sessions; do
  asserts=$(( asserts + 1 ))
  if ! grep -Eq "$PAYLOAD_RE" <<<"$(strip_archive_dir "SELECT $col FROM automation_runs;")"; then
    note_fail "the archive-directory allowance hides a reference to the column-shaped name $col"
  fi
done
if grep -Eq "$PAYLOAD_RE" <<<"$noncomment"; then
  note_fail "the script must not read a run's payload columns"
fi

# A column allow-list is defeated by a wildcard: `SELECT *` pulls every payload column into the row
# buffer without any forbidden name appearing in the source, so the assertion above would pass.
asserts=$(( asserts + 1 ))
if grep -Eq 'SELECT[[:space:]]+\*' <<<"$noncomment"; then
  note_fail "the script must not SELECT * — it would pull payload columns in unnamed"
fi

# The fixtures deliberately carry a payload, so a leak would surface in output.
asserts=$(( asserts + 1 ))
db=$TMP/dead.db
run_check "$db"
case "$OUT" in
  *PRIVATE-ERROR-PAYLOAD*) note_fail "a run's error payload reached the check's output" ;;
esac

# --- an explicitly EMPTY --automation must not widen to every automation ------------------------
# The failure this pins is silent: the request was for one automation, and testing the value rather
# than the flag turned it into a sweep of all of them, reporting on lanes nobody asked about.
db=$TMP/emptyauto.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 no
run_check "$db" --automation ""
expect_rc 2 "an empty --automation must be UNKNOWN, never a silent sweep of every automation"
expect_out "must not be empty" "the empty --automation refusal must say so"

# --- a NAMED but INACTIVE automation must not be judged ------------------------------------------
# An inactive lane does not dispatch, so its newest settled runs are old by construction and would
# classify as a dead lane. That is a false NOT-PRODUCING on the one verdict this check exists to make.
db=$TMP/inactive.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_automation "$db" lane-b INACTIVE
add_run "$db" lane-b $(( GRACE_MS + 60000 ))  4 no
add_run "$db" lane-b $(( GRACE_MS + 900000 )) 5 no
run_check "$db" --automation lane-b
expect_rc 2 "an inactive automation must be UNKNOWN, never NOT-PRODUCING"
expect_out "not an ACTIVE automation" "the inactive refusal must name the reason"

# --- a named automation the scheduler is not dispatching is NAMED on stdout (monorepo#4116) -------
# Still UNKNOWN. The lane watch judges a lane entry by entry and must tell "nothing is dispatching
# this automation" (not created yet, or not ACTIVE) from "a run that could not be judged": only the
# second may hold back the outage of the lane's other entry. A program reads the line, so it is
# asserted whole and on stdout alone.
stdout_of() { bash "$SCRIPT" --store "$1" --sessions "$TMP/sessions" --now-ms "$NOW_MS" "${@:2}" 2>/dev/null || true; }
expect_stdout() {
  asserts=$(( asserts + 1 ))
  [ "$3" = "$1" ] || note_fail "$2 (stdout was: $3)"
}
expect_stdout "  NOT-SCHEDULED  lane-b — the scheduler holds this automation, and it is not ACTIVE" \
  "an automation that is not ACTIVE is named as not scheduled" "$(stdout_of "$db" --automation lane-b)"
run_check "$db" --automation lane-c
expect_rc 2 "an automation the store does not hold must be UNKNOWN, never a verdict"
expect_stdout "  NOT-SCHEDULED  lane-c — the scheduler holds no automation with this id (not created yet, or removed)" \
  "an automation the store does not hold is named as not scheduled" "$(stdout_of "$db" --automation lane-c)"
expect_stdout "" "--quiet prints no NOT-SCHEDULED line" "$(stdout_of "$db" --quiet --automation lane-c)"
# CONTROLS. An ACTIVE automation never carries the marker, whether it can be judged or not: lane-a
# has no settled run at all, which is "could not judge" and must stay distinguishable.
run_check "$db" --automation lane-a
expect_rc 2 "control: an ACTIVE automation with no settled run is UNKNOWN"
expect_out_not "NOT-SCHEDULED" "an ACTIVE automation that cannot be judged must not be named as not scheduled"

# --- a run just OVER the pre-flight window is not a pre-flight stop -------------------------------
# Whole-second truncation classified `N*1000 + 999` ms as exactly N seconds, so a run genuinely over
# a threshold counted as under it. Both runs sit 999 ms over the pre-flight window, so the comparison
# precision is the only thing deciding the verdict.
db=$TMP/justover.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run_ms "$db" lane-a $(( GRACE_MS + 60000 ))  600999 no
add_run_ms "$db" lane-a $(( GRACE_MS + 900000 )) 600999 no
run_check "$db"
expect_rc 2 "a run 999ms over the pre-flight window must not be counted a pre-flight stop"
expect_out "600999ms" "the verdict must report the millisecond duration it actually compared"
expect_out_not "NOT-PRODUCING" "999ms over the window must not reach the dead-lane verdict"

# Just over the STUB window but inside the pre-flight one: duration alone is unproven.
db=$TMP/overstub.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run_ms "$db" lane-a $(( GRACE_MS + 60000 ))  60999 no
add_run_ms "$db" lane-a $(( GRACE_MS + 900000 )) 60999 no
run_check "$db"
expect_rc 2 "a run past the stub window needs evidence beyond duration to establish a stop"
expect_out "short-window=2/2" "the duration classification must remain observable"
expect_out_not "with no inbox item" "a run past the stub window must not be worded as a stub"

# --- a NEGATIVE duration is corrupt timing data, not a long run ----------------------------------
# updated_at before created_at cannot describe a real run. Treating it as a large duration made it a
# non-stub, which fed the healthy verdict — the same fall-through the field validation exists to stop.
db=$TMP/negdur.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run_ms "$db" lane-a $(( GRACE_MS + 60000 ))  -5000 no
add_run_ms "$db" lane-a $(( GRACE_MS + 900000 )) -5000 no
run_check "$db"
expect_rc 2 "a negative run duration must be UNKNOWN, never a silent non-stub"
expect_out "unparsable run row" "a negative duration must report as an unparsable row"

# --- a lane that has STOPPED DISPATCHING must not read healthy (monorepo#3333) --------------------
# When the scheduler stops, no new run is written, so the newest settled runs stay the last healthy
# ones. Measured 2026-09-13: both Codex automations had missed their slots for five hours and read OK.
# The runs here are deliberately healthy, so the overdue slot is the only thing that can decide.
db=$TMP/stopped.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE $(( NOW_MS - GRACE_MS - 3600000 ))
add_run "$db" lane-a $(( 5 * 3600000 )) 900 yes
add_run "$db" lane-a $(( 6 * 3600000 )) 800 yes
run_check "$db"
expect_rc 1 "an automation whose scheduled run is overdue past grace must be NOT-PRODUCING"
expect_out "NOT-PRODUCING" "a stopped scheduler must reach the not-producing verdict"
expect_out "overdue" "the verdict must say the scheduled run is overdue, not that the runs were stubs"

# A slot that is due but still inside the grace window is ordinary dispatch jitter, not an outage.
db=$TMP/due.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE $(( NOW_MS - 60000 ))
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
run_check "$db"
expect_rc 0 "a slot overdue by less than the grace window must stay OK"

# A stopped scheduler is known without run history, so thin history must not downgrade it to UNKNOWN.
db=$TMP/stopped-thin.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE $(( NOW_MS - GRACE_MS - 3600000 ))
add_run "$db" lane-a $(( 5 * 3600000 )) 900 yes
run_check "$db"
expect_rc 1 "an overdue slot must outrank too-little settled history"

# A missing next-run time cannot prove the scheduler is still dispatching, so it is UNKNOWN, never OK.
db=$TMP/nonext.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
sqlite3 "$db" "UPDATE automations SET next_run_at = NULL WHERE id = 'lane-a';"
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
run_check "$db"
expect_rc 2 "a missing next_run_at must be UNKNOWN"
expect_out "no usable scheduled next run" "a missing next run must say why it could not judge"

# A NON-EMPTY malformed value takes the other half of that guard, and it is a FAIL-OPEN without it:
# `[ invalid -lt … ]` errors inside an `if` condition, which neither `set -e` nor the ERR trap sees,
# so the overdue test reads false and the lane falls through to the run classifier and reports OK.
# Ablated 2026-09-13: guard narrowed to `'')` ⇒ exit 0. The diagnostic pins that the value was
# rejected by the guard itself rather than by some later failure.
db=$TMP/badnext.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
sqlite3 "$db" "UPDATE automations SET next_run_at = 'invalid' WHERE id = 'lane-a';"
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
run_check "$db"
expect_rc 2 "a non-numeric next_run_at must be UNKNOWN"
expect_out "no usable scheduled next run" "a malformed next run must be rejected by the guard, not by an internal failure"

# Schema drift on the new dependency is diagnosed like the others, never read as healthy.
db=$TMP/next-schema.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
sqlite3 "$db" "ALTER TABLE automations RENAME COLUMN next_run_at TO upcoming_at;"
run_check "$db"
expect_rc 2 "a missing next_run_at column must be UNKNOWN"
expect_out "automations.next_run_at is missing" "next_run_at schema drift must name the missing dependency"

# --- cause class and account scope (monorepo#2908) -----------------------------------------------
# A NOT-PRODUCING verdict used to name no cause, so every outage re-derived it by hand. And a
# per-automation OK survived an account-wide refusal: measured 2026-09-15, `daily-ai-engineer` had 12
# consecutive `usage_limit_exceeded` stubs while `agent-improver` read OK because the older of its two
# newest settled runs was still healthy — its own newest run was the same 3-second refusal.
SESS=$TMP/sessions

# add_rollout <db> <automation> <codex_error_info>
# Attaches an outcome record to the automation's NEWEST run, shaped like the runtime's own: the
# classifier sits beside an operator-facing message that must never reach the check's output.
add_rollout() {
  local tid
  tid=$(sqlite3 "$1" "SELECT thread_id FROM automation_runs WHERE automation_id='$2' ORDER BY updated_at DESC LIMIT 1;")
  mkdir -p "$SESS/2026/09/15"
  printf '%s\n' '{"type":"session_meta","payload":{"id":"fixture"}}' \
    "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"t\",\"error\":{\"message\":\"PRIVATE-ROLLOUT-MESSAGE\",\"codex_error_info\":\"$3\"}}}" \
    > "$SESS/2026/09/15/rollout-2026-09-15T00-00-00-$tid.jsonl"
}

# Successful tool work and a normal runtime completion do not prove useful delivery,
# but neither does their short duration prove a pre-flight stop (#4208).
for duration in 540 660; do
  db=$TMP/completed-$duration.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
  add_run "$db" lane-a $(( GRACE_MS + 900000 )) "$duration" yes
  add_run "$db" lane-a $(( GRACE_MS + 60000 )) "$duration" yes
  mkdir -p "$SESS/completed"
  while IFS= read -r tid; do
    printf '%s\n' \
      '{"type":"response_item","payload":{"type":"function_call","name":"verify","call_id":"check"}}' \
      '{"type":"response_item","payload":{"type":"function_call_output","call_id":"check","output":"PRIVATE-SUCCESS-NOTICE"}}' \
      '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"fixture","error":null}}' \
      > "$SESS/completed/rollout-fixture-$tid.jsonl"
  done < <(sqlite3 "$db" "SELECT thread_id FROM automation_runs;")
  run_check "$db"
  if [ "$duration" = 540 ]; then
    expect_rc 2 "a completed short audit is unknown without attributable outcome evidence"
    expect_out "UNKNOWN  lane-a" "normal completion cannot become a short-run outage"
    expect_out_not "NOT-PRODUCING" "successful short runtime records cannot prove a stop"
  else
    expect_rc 0 "the existing long completed-run baseline must remain healthy"
  fi
  expect_out_not "PRIVATE-SUCCESS-NOTICE" "a completion notice must remain private and non-authoritative"
done

# A short window with an explicit refusal remains actionable, even with inbox items.
db=$TMP/short-refusal.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 540 yes
add_run "$db" lane-a $(( GRACE_MS + 60000 )) 540 yes
add_rollout "$db" lane-a usage_limit_exceeded
run_check "$db"
expect_rc 1 "a corroborated short quota refusal must remain NOT-PRODUCING"
expect_out "cause=quota/billing" "the runtime classifier, rather than duration, establishes the refusal"

# A partial runtime record cannot resolve a duration-only unknown.
add_rollout "$db" lane-a unknown
tid=$(sqlite3 "$db" "SELECT thread_id FROM automation_runs ORDER BY updated_at DESC LIMIT 1;")
printf '{"type":"event_msg","payload":' >> "$SESS/2026/09/15/rollout-2026-09-15T00-00-00-$tid.jsonl"
run_check "$db"
expect_rc 2 "an incomplete outcome record keeps a short window UNKNOWN"
expect_out_not "NOT-PRODUCING" "a partial read cannot establish an outage"

# An all-stub lane names its cause class.
db=$TMP/cause-quota.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 no
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
add_rollout "$db" lane-a usage_limit_exceeded
run_check "$db"
expect_rc 1 "an all-stub lane refused for quota must still be NOT-PRODUCING"
expect_out "cause=quota/billing" "the verdict must name the bounded cause class"
expect_out_not "PRIVATE-ROLLOUT-MESSAGE" "the outcome record's message must never reach the output"
expect_out_not "usage_limit_exceeded" "the raw classifier is mapped to a bounded class, never echoed"

# No outcome record is an UNKNOWN cause, never a missing verdict.
db=$TMP/cause-none.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 no
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
run_check "$db"
expect_rc 1 "an all-stub lane with no outcome record must still be NOT-PRODUCING"
expect_out "cause=unknown" "an unfindable cause must be reported as unknown"

# THE LIVE SHAPE: one automation all stubs, the other's newest run the same refusal beside a healthy run.
db=$TMP/acct-live.db; mkstore "$db"; add_automation "$db" lane-e ACTIVE; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-e $(( GRACE_MS + 900000 )) 4 no
add_run "$db" lane-e $(( GRACE_MS + 60000 ))  3 no
add_rollout "$db" lane-e usage_limit_exceeded
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 120000 ))  3 no
add_rollout "$db" lane-i usage_limit_exceeded
run_check "$db"
expect_rc 1 "an account-wide refusal must be NOT-PRODUCING"
expect_out "NOT-PRODUCING  lane-i" "a healthy OLDER run must not certify an automation whose newest run the account refused"
expect_out "account-scoped" "the account-scope verdict must say why a mixed window did not read OK"
expect_out_not "OK  lane-i" "the refused automation must not also be reported OK"

# The cross-read names ONE automation, so scope must not depend on which one was asked about.
run_check "$db" --automation lane-i
expect_rc 1 "a scoped check must still see its own account-scoped refusal"

# A lane that has not dispatched since a SIBLING's account-scoped refusal is not proven producing.
db=$TMP/acct-sibling.db; mkstore "$db"; add_automation "$db" lane-e ACTIVE; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-e $(( GRACE_MS + 900000 )) 4 no
add_run "$db" lane-e $(( GRACE_MS + 60000 ))  3 no
add_rollout "$db" lane-e usage_limit_exceeded
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 3600000 )) 800 yes
run_check "$db" --automation lane-i
expect_rc 1 "an automation with no run since a sibling's account-scoped refusal must be NOT-PRODUCING"
expect_out "on lane-e" "the verdict must name the automation whose refusal it rests on"

# Control: a NON-account cause changes nothing — a mixed window stays OK.
db=$TMP/cause-transient.db; mkstore "$db"; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 120000 ))  3 no
add_rollout "$db" lane-i server_overloaded
run_check "$db"
expect_rc 0 "a per-run cause must not escalate to an account-wide verdict"
expect_out_not "NOT-PRODUCING" "a transient per-run failure beside a healthy run must stay OK"

# The mapping is EXACT: a lookalike classifier is unknown, never account-scoped.
db=$TMP/cause-lookalike.db; mkstore "$db"; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 120000 ))  3 no
add_rollout "$db" lane-i usage_limit_exceeded_v2
run_check "$db"
expect_rc 0 "a prefix-extended classifier must not be read as an account-scoped refusal"

# Recovery: a healthy run ANYWHERE on the account after the refusal means it has cleared.
db=$TMP/acct-cleared.db; mkstore "$db"; add_automation "$db" lane-e ACTIVE; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 3600000 )) 3 no
add_rollout "$db" lane-i usage_limit_exceeded
add_run "$db" lane-e $(( GRACE_MS + 1800000 )) 800 yes
add_run "$db" lane-e $(( GRACE_MS + 60000 ))  900 yes
run_check "$db"
expect_rc 0 "a healthy run after the refusal clears the account-scope verdict"

# Recovery compares SETTLEMENT times, not start times. The newest settled run is selected by
# `updated_at`, so the refusal marker and the producing runs it is compared against must be too.
# Otherwise a run that STARTED after the refusal began but SETTLED before it ended clears the
# refusal, and the sibling lane reads OK while the account is still refusing — a false certification
# in the one direction this check exists to prevent.
db=$TMP/acct-order.db; mkstore "$db"; add_automation "$db" lane-e ACTIVE; add_automation "$db" lane-i ACTIVE
add_run    "$db" lane-e $(( GRACE_MS + 900000 )) 4    no          # older stub
add_run_ms "$db" lane-e $(( GRACE_MS + 60000 ))  4000 no          # the refusal: settles last
add_rollout "$db" lane-e usage_limit_exceeded
add_run    "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes         # long-past producing run
# Nested inside the refusal's window: created_at is LATER than the refusal's, updated_at EARLIER.
add_run_ms "$db" lane-i $(( GRACE_MS + 61000 ))  1000 yes
run_check "$db"
expect_rc 1 "a run nested inside the refusal's window must not clear an account-scoped refusal"
expect_out "NOT-PRODUCING  lane-i" "a run that settled before the refusal must not certify the sibling lane"
expect_out "account-scoped" "the verdict must still name the account scope"
expect_out_not "OK  lane-i" "a start-time comparison would have reported this lane OK"

# A pre-flight notice does not clear an account-scoped refusal (monorepo#3929).
# A refusal is cleared by a producing run anywhere on the account. A notice from a run that
# stopped at start-up is not production, so it must not clear one either.
db=$TMP/preflight-acct.db; mkstore "$db"; add_automation "$db" lane-e ACTIVE; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-e $(( GRACE_MS + 3660000 )) 4 no
add_run "$db" lane-e $(( GRACE_MS + 1800000 )) 4 no             # the refusal
add_rollout "$db" lane-e usage_limit_exceeded
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes          # produced BEFORE the refusal
add_run "$db" lane-i $(( GRACE_MS + 60000 ))   200 yes          # a notice AFTER it, from a pre-flight stop
run_check "$db"
expect_rc 1 "a pre-flight notice after a refusal must not clear it"
expect_out "NOT-PRODUCING  lane-i" "the sibling lane must stay NOT-PRODUCING behind the refusal"

# A refusal that took longer than the stub window is still a refusal. A 200-second run refused for
# quota is a pre-flight stop with a proven account-scoped cause, so a sibling automation asked about
# on its own must not read OK from its older healthy runs.
db=$TMP/preflight-acct-long.db; mkstore "$db"; add_automation "$db" lane-e ACTIVE; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-e $(( GRACE_MS + 3660000 )) 900 yes
add_run "$db" lane-e $(( GRACE_MS + 60000 ))   200 no              # the refusal, 200 s long
add_rollout "$db" lane-e usage_limit_exceeded
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 3600000 )) 800 yes
run_check "$db" --automation lane-i
expect_rc 1 "a quota refusal longer than the stub window must still reach the sibling automation"
expect_out "account-scoped" "the verdict must name the account scope"

# --- archived outcome records (monorepo#3950) ----------------------------------------------------
# The runtime MOVES a run's outcome record out of the dated sessions tree into a flat archive folder
# once the run is archived, and almost every scheduled run is archived within hours. Measured
# 2026-10-07: of the newest 30 archived scheduled runs, 0 records were under the sessions tree and 30
# in the archive folder — so the cause read `unknown` for every one of them.
ARCH=$TMP/archived_sessions

# archive_rollout <db> <automation> <codex_error_info>
# Same record as add_rollout, written ONLY to the archive folder, flat, as the runtime leaves it.
archive_rollout() {
  local tid
  tid=$(sqlite3 "$1" "SELECT thread_id FROM automation_runs WHERE automation_id='$2' ORDER BY updated_at DESC LIMIT 1;")
  mkdir -p "$ARCH"
  printf '%s\n' '{"type":"session_meta","payload":{"id":"fixture"}}' \
    "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"t\",\"error\":{\"message\":\"PRIVATE-ROLLOUT-MESSAGE\",\"codex_error_info\":\"$3\"}}}" \
    > "$ARCH/rollout-2026-09-15T00-00-00-$tid.jsonl"
  # The reach guard: the record must exist in the archive and NOT under the sessions tree, or the
  # case below would pass on the old lookup and prove nothing.
  asserts=$(( asserts + 1 ))
  if [ ! -s "$ARCH/rollout-2026-09-15T00-00-00-$tid.jsonl" ] ||
     [ -n "$(find "$SESS" -type f -name "rollout-*-$tid.jsonl" 2>/dev/null)" ]; then
    note_fail "fixture error: the archived record for $tid is not archive-only"
  fi
}

# A stopped run whose record is only in the archive folder still names its cause.
db=$TMP/arch-quota.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 no
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
archive_rollout "$db" lane-a usage_limit_exceeded
run_check "$db"
expect_rc 1 "an all-stub lane whose record is archived must still be NOT-PRODUCING"
expect_out "cause=quota/billing" "an archived outcome record must still yield the cause class"
expect_out_not "PRIVATE-ROLLOUT-MESSAGE" "an archived record's message must never reach the output"
expect_out_not "usage_limit_exceeded" "an archived record's raw classifier is never echoed"

# The account-wide rule applies to an archived refusal exactly as to a live one.
db=$TMP/arch-acct.db; mkstore "$db"; add_automation "$db" lane-e ACTIVE; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-e $(( GRACE_MS + 900000 )) 4 no
add_run "$db" lane-e $(( GRACE_MS + 60000 ))  3 no
archive_rollout "$db" lane-e usage_limit_exceeded
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 3600000 )) 800 yes
run_check "$db" --automation lane-i
expect_rc 1 "an archived account-scoped refusal must reach the sibling automation"
expect_out "account-scoped" "the verdict must name the account scope for an archived refusal"

# The archive folder is named explicitly when it is not beside the sessions tree.
db=$TMP/arch-flag.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 no
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
archive_rollout "$db" lane-a usage_limit_exceeded
mv "$ARCH" "$TMP/elsewhere"
run_check "$db"
expect_rc 1 "a record that is in neither place must leave the verdict NOT-PRODUCING"
expect_out "cause=unknown" "a record present in neither place must read unknown"
run_check "$db" --archived-sessions "$TMP/elsewhere"
expect_out "cause=quota/billing" "--archived-sessions must name the archive folder"
mv "$TMP/elsewhere" "$ARCH"

# A record in neither place never escalates: the mixed window stays OK.
db=$TMP/arch-none.db; mkstore "$db"; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 120000 ))  3 no
run_check "$db"
expect_rc 0 "a run with no record in either place must not escalate"
expect_out_not "NOT-PRODUCING" "an unfindable cause must leave a mixed window OK"

# The archive is read with the same EXACT mapping: a lookalike there is unknown too.
db=$TMP/arch-lookalike.db; mkstore "$db"; add_automation "$db" lane-i ACTIVE
add_run "$db" lane-i $(( GRACE_MS + 7200000 )) 900 yes
add_run "$db" lane-i $(( GRACE_MS + 120000 ))  3 no
archive_rollout "$db" lane-i usage_limit_exceeded_v2
run_check "$db"
expect_rc 0 "a lookalike classifier in the archive must not be read as an account-scoped refusal"

# The archive works when the sessions tree does not exist at all (a store with only archived runs).
db=$TMP/arch-only.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 5 no
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  4 no
archive_rollout "$db" lane-a usage_limit_exceeded
set +e
OUT=$(bash "$SCRIPT" --store "$db" --sessions "$TMP/no-such-sessions" --archived-sessions "$ARCH" --now-ms "$NOW_MS" 2>&1)
RC=$?
set -e
expect_rc 1 "a missing sessions tree must not change the verdict"
expect_out "cause=quota/billing" "the archive must be read even when the sessions tree is absent"

# An option with no value is UNKNOWN, like every other knob.
run_check "$db" --archived-sessions
expect_rc 2 "--archived-sessions without a value must be UNKNOWN"

# --- the declared scheduler store (monorepo#4787) --------------------------------------------------
# The runtime moved its scheduler from codex-dev.db to codex.db and left the old file behind with
# its automations still ACTIVE. Reading that file reported a producing lane as stopped for six days.
# Without --store, the check reads the declared codex.db and refuses it when another scheduler store
# beside it is newer or unreadable. Timestamps may refuse a store, never pick one.
run_default() {
  set +e
  OUT=$(CODEX_HOME="$1" bash "$SCRIPT" --sessions "$TMP/sessions" --now-ms "$NOW_MS" "${@:2}" 2>&1)
  RC=$?
  set -e
}
# add_obsolete <db> <id> <last_run_at_ms> — an abandoned store: ACTIVE, slot long overdue.
add_obsolete() {
  sqlite3 "$1" "INSERT INTO automations (id,status,rrule,next_run_at,last_run_at,updated_at)
                VALUES ('$2','ACTIVE','RRULE:FREQ=DAILY',$(( $3 + 3600000 )),$3,$3);"
}
OLD_MS=$(( NOW_MS - 6 * 86400000 ))

# Both stores present, the abandoned one ACTIVE and overdue: the declared healthy store decides.
home=$TMP/home-migrated; mkdir -p "$home/sqlite"
mkstore "$home/sqlite/codex-dev.db"; add_obsolete "$home/sqlite/codex-dev.db" lane-a "$OLD_MS"
db=$home/sqlite/codex.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
run_default "$home"
expect_rc 0 "an abandoned store beside the declared one must not report a producing lane as stopped"
expect_out "store=$db" "the default run must read the declared store"
expect_out_not "overdue" "the abandoned store's overdue slot must not be read"
run_default "$home" --resolve-store
expect_rc 0 "--resolve-store must succeed on a verified declared store"
expect_out "$db" "--resolve-store must print the declared store"

# A store with no automations table beside it is not a scheduler store and is ignored.
sqlite3 "$home/sqlite/codex-thread-summaries-dev.db" "CREATE TABLE summaries (id TEXT);"
run_default "$home" --resolve-store
expect_rc 0 "a non-scheduler database beside the declared store must not make it ambiguous"

# The declared store genuinely overdue, the abandoned one older still: a real outage is reported.
home=$TMP/home-overdue; mkdir -p "$home/sqlite"
mkstore "$home/sqlite/codex-dev.db"; add_obsolete "$home/sqlite/codex-dev.db" lane-a "$OLD_MS"
db=$home/sqlite/codex.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE $(( NOW_MS - GRACE_MS - 3600000 ))
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
run_default "$home"
expect_rc 1 "a genuinely overdue declared store must be NOT-PRODUCING"
expect_out "overdue" "the real outage must be named as overdue"

# The other store recorded a LATER dispatch: the runtime may have moved again, so UNKNOWN.
home=$TMP/home-stale; mkdir -p "$home/sqlite"
db=$home/sqlite/codex.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
mkstore "$home/sqlite/codex-next.db"; add_obsolete "$home/sqlite/codex-next.db" lane-a $(( NOW_MS + 60000 ))
run_default "$home"
expect_rc 2 "a declared store older than another scheduler store must be UNKNOWN"
expect_out "declared scheduler store is stale" "the refusal must say the declaration is stale"
expect_out_not "OK  lane-a" "a stale declaration must not certify the lane"
run_default "$home" --resolve-store
expect_rc 2 "--resolve-store must refuse a stale declaration"

# The newer dispatch only in the other store's run table still makes the declaration stale.
home=$TMP/home-stale-runs; mkdir -p "$home/sqlite"
db=$home/sqlite/codex.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
mkstore "$home/sqlite/codex-next.db"; add_obsolete "$home/sqlite/codex-next.db" lane-a "$OLD_MS"
sqlite3 "$home/sqlite/codex-next.db" "INSERT INTO automation_runs (thread_id,automation_id,status,created_at,updated_at)
  VALUES ('t-next','lane-a','PENDING_REVIEW',$(( NOW_MS + 60000 )),$(( NOW_MS + 60000 )));"
run_default "$home"
expect_rc 2 "a later run recorded only in another store's run table must make the declaration stale"

# Another file that cannot be read as a database makes the declaration ambiguous.
home=$TMP/home-ambiguous; mkdir -p "$home/sqlite"
db=$home/sqlite/codex.db; mkstore "$db"; add_automation "$db" lane-a ACTIVE
add_run "$db" lane-a $(( GRACE_MS + 60000 ))  900 yes
add_run "$db" lane-a $(( GRACE_MS + 900000 )) 800 yes
printf 'not a database\n' > "$home/sqlite/codex-dev.db"
run_default "$home"
expect_rc 2 "an unreadable store beside the declared one must be UNKNOWN"
expect_out "ambiguous" "the refusal must say the declaration is ambiguous"

# Only the abandoned store exists: never fall back to it.
home=$TMP/home-undeclared; mkdir -p "$home/sqlite"
mkstore "$home/sqlite/codex-dev.db"; add_obsolete "$home/sqlite/codex-dev.db" lane-a "$OLD_MS"
run_default "$home"
expect_rc 2 "a missing declared store must be UNKNOWN, never a fallback to another file"
expect_out "declared scheduler store not found" "the refusal must name the missing declared store"

# An explicit --store is the caller's choice and is read as given.
run_check "$home/sqlite/codex-dev.db" --resolve-store
expect_rc 0 "--resolve-store with --store must print the caller's store"
expect_out "codex-dev.db" "an explicit --store is never replaced by the declared one"
run_check ""
expect_rc 2 "an empty --store must be UNKNOWN, not a silent switch to the declared store"

# Structural privacy: the outcome record is read for its classifier only.
asserts=$(( asserts + 1 ))
noncomment=$(grep -vE '^[[:space:]]*#' "$SCRIPT" || true)
if grep -Eq '(^|[^A-Za-z0-9_])message([^A-Za-z0-9_]|$)' <<<"$noncomment"; then
  note_fail "the script must not read the outcome record's message"
fi

echo "codex-lane-liveness.test.sh: $asserts assertions, $fails failure(s)"
# A floor on the count, so deleting a whole section cannot leave the suite green and silent.
if [ "$asserts" -lt 170 ]; then
  echo "FAIL: only $asserts assertions ran — a section is missing" >&2
  exit 1
fi
[ "$fails" -eq 0 ] || exit 1
echo "OK"
completed=1
