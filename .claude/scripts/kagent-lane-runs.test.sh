#!/usr/bin/env bash
# test-inputs: .claude/guides/issues-and-board.md .claude/plugin-consumption/agent-instances.json
# test-inputs: .claude/scripts/board-flow-fields.sh .claude/scripts/board-flow-fields.test.sh
# test-inputs: .claude/scripts/finops-snapshot.sh .claude/scripts/flow-scorecard.sh
# test-inputs: .claude/scripts/flow-scorecard.test.sh .claude/scripts/platform-live-health.sh
# test-inputs: .claude/scripts/platform-live-health.test.sh .claude/scripts/prod-kube-context.sh
# test-inputs: .claude/scripts/prod-kube-context.test.sh .claude/scripts/squash-closing-keywords.sh
# test-inputs: .claude/scripts/squash-closing-keywords.test.sh .github/workflows/ci.yaml AGENTS.md
# shellcheck disable=SC2016 # The backticks in the fixtures are literal Markdown, not expansions.
# kagent-lane-runs.test.sh — RED/GREEN coverage for kagent-lane-runs.sh (monorepo#4870) against a
# stub kubectl that serves recorded rclone folder indexes. No cluster, no kubeconfig, no network.
#
# The reader's job is to fail closed. So beside every clean read, each way the store can be unseen
# is asserted to be UNKNOWN (exit 2) and never an empty list or a verdict: a refused, unreachable,
# unavailable or missing reader; a page that is not an rclone index, or one cut off; a runs/ folder
# holding something that is not a run. The liveness verdicts are pinned against the cadence row,
# and the real AGENTS.md row is read too, so editing it into a shape the reader cannot read fails
# here rather than in a scheduled run.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
reader="$root/.claude/scripts/kagent-lane-runs.sh"
tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "kagent-lane-runs.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT

fails=0
asserts=0
note_fail() {
  echo "FAIL: $1" >&2
  fails=$((fails + 1))
}
pass() { echo "ok   $1"; }

# The stub answers `kubectl --context prod-ctx --request-timeout=<t> get --raw <reader proxy>/<path>`
# from <base>/<path with / as _> (the root is `_root`), prints <base>/<key>.err and fails when that
# exists, prints <base>/<key>.partial and then fails when that exists, and fails as NotFound
# otherwise. <base> is $FAKE for the agentic-engineer store, the reader's default, and $FAKE/improver
# for the agent-improver store. Every request is logged, one to the agent-improver store prefixed
# `improver:`. Anything outside the two readers' proxy paths, the retired first store's reader
# included, is refused with 64, so a read anywhere else fails the case that made it. Every kubeconfig read is logged to $FAKE/config.calls, and every --context the stub is given,
# before it is checked, to $FAKE/contexts.
cat >"$tmp/kubectl" <<'EOF'
#!/usr/bin/env bash
[ "$1" != --context ] || printf 'context=[%s]\n' "$2" >>"$FAKE/contexts"
if [ "$1" = config ]; then
  echo config >>"$FAKE/config.calls"
  [ ! -e "$FAKE/config.fail" ] || exit 1
  printf '{"contexts":[{"name":"admin-ctx","context":{"cluster":"prod","user":"admin"}},{"name":"prod-ctx","context":{"cluster":"prod","user":"oidc-user"}}]}'
  exit 0
fi
[ "$1" = --context ] && [ "$2" = prod-ctx ] || { echo "stub: unexpected context" >&2; exit 64; }
case "$3" in --request-timeout=*) ;; *) echo "stub: no request timeout" >&2; exit 64 ;; esac
[ "$4" = get ] && [ "$5" = --raw ] && [ $# -eq 6 ] || { echo "stub: not a raw get" >&2; exit 64; }
services=/api/v1/namespaces/agentic-engineer/services
case "$6" in
  "$services/agentic-engineer-lane-store-reader/proxy/"*)
    path=${6#"$services/agentic-engineer-lane-store-reader/proxy/"}; base=$FAKE; tag="" ;;
  "$services/agentic-engineer-claude-2-lane-store-reader/proxy/"*)
    path=${6#"$services/agentic-engineer-claude-2-lane-store-reader/proxy/"}; base=$FAKE/claude-2; tag="claude-2:" ;;
  "$services/agentic-engineer-openai-2-lane-store-reader/proxy/"*)
    path=${6#"$services/agentic-engineer-openai-2-lane-store-reader/proxy/"}; base=$FAKE/openai-2; tag="openai-2:" ;;
  "$services/agentic-engineer-openai-lane-store-reader/proxy/"*)
    path=${6#"$services/agentic-engineer-openai-lane-store-reader/proxy/"}; base=$FAKE/openai; tag="openai:" ;;
  "$services/agent-improver-lane-store-reader/proxy/"*)
    path=${6#"$services/agent-improver-lane-store-reader/proxy/"}; base=$FAKE/improver; tag="improver:" ;;
  *) echo "stub: outside the reader proxies" >&2; exit 64 ;;
esac
printf '%s %s%s\n' "$3" "$tag" "$path" >>"$FAKE/requests"
key=${path//\//_}
[ -n "$key" ] || key=_root
# <base>/ALL.err fails every read of that store, as an RBAC refusal of its Service does.
if [ -e "$base/ALL.err" ]; then cat "$base/ALL.err" >&2; exit 1; fi
if [ -e "$base/$key.err" ]; then cat "$base/$key.err" >&2; exit 1; fi
if [ -e "$base/$key.partial" ]; then cat "$base/$key.partial"; echo 'error: unexpected EOF' >&2; exit 1; fi
[ -e "$base/$key" ] || { echo 'Error from server (NotFound): the server could not find the requested resource' >&2; exit 1; }
cat "$base/$key"
EOF
chmod +x "$tmp/kubectl"

# index <entry>... — an rclone `serve http` folder index, reduced from the v1.75.2 template
# (lib/http/templates/index.html) to the markup around its entries: the breadcrumb, sort and
# "Go up" links, then one row per entry with its name link and, for a folder, its zip link. An
# entry ending in / is a folder.
index() {
  local e
  printf '<!DOCTYPE html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n<title>listing</title>\n</head>\n<body>\n'
  printf '\t\t<header>\n\t\t\t<h1>\n\t\t\t\t<a href="/">/</a>\n\t\t\t\t<a class="zip-root" href="?download=zip" title="Download root as .zip">\n\t\t\t\t</a>\n\t\t\t</h1>\n\t\t</header>\n'
  printf '\t\t<main>\n\t\t\t<div class="listing">\n\t\t\t\t<table aria-describedby="summary">\n\t\t\t\t\t<thead>\n\t\t\t\t\t<tr>\n\t\t\t\t\t\t<th></th>\n'
  printf '\t\t\t\t\t\t<th>\n\t\t\t\t\t\t\t<a href="?sort=name&order=asc" class="order">Name</a>\n\t\t\t\t\t\t</th>\n\t\t\t\t\t</tr>\n\t\t\t\t\t</thead>\n\t\t\t\t\t<tbody>\n'
  printf '\t\t\t\t\t<tr>\n\t\t\t\t\t\t<td></td>\n\t\t\t\t\t\t<td>\n\t\t\t\t\t\t\t<a href="..">\n\t\t\t\t\t\t\t\t<span class="goup">Go up</span>\n\t\t\t\t\t\t\t</a>\n\t\t\t\t\t\t</td>\n\t\t\t\t\t</tr>\n'
  for e in "$@"; do
    printf '\t\t\t\t\t<tr class="file">\n\t\t\t\t\t\t<td>\n\t\t\t\t\t\t</td>\n\t\t\t\t\t\t<td>\n'
    printf '\t\t\t\t\t\t\t<span class="name"><a href="%s">%s</a></span>\n' "$e" "$e"
    case "$e" in
    */)
      printf '\t\t\t\t\t\t\t<a class="zip" href="%s?download=zip" title="Download folder as .zip">\n\t\t\t\t\t\t\t</a>\n' "$e"
      printf '\t\t\t\t\t\t</td>\n\t\t\t\t\t\t<td data-order="-1">&mdash;</td>\n'
      ;;
    *) printf '\t\t\t\t\t\t</td>\n\t\t\t\t\t\t<td data-order="42"><size>42</size></td>\n' ;;
    esac
    printf '\t\t\t\t\t\t<td class="hideable"><time datetime="2026-11-09T03:00:00Z">2026-11-09T03:00:00Z</time></td>\n\t\t\t\t\t\t<td class="hideable"></td>\n\t\t\t\t\t</tr>\n'
  done
  printf '\t\t\t\t\t</tbody>\n\t\t\t\t</table>\n\t\t\t</div>\n\t\t</main>\n\t</body>\n</html>\n'
}

# index_v176 <entry>... — the same index from rclone's v1.76.0 template, which the lane store has
# served since devantler-tech/platform#6220, reduced from a live page to the markup around its
# entries: the breadcrumb, the summary with the page's own folder and file counts, the "Go up" row,
# one row per entry (its class carries `dir` and data attributes, its name link starts with ./),
# and the placeholder row the page's filter shows.
index_v176() {
  local e dirs=0 files=0
  for e in "$@"; do case "$e" in */) dirs=$((dirs + 1)) ;; *) files=$((files + 1)) ;; esac done
  printf '<!DOCTYPE html>\n<html>\n\t<head>\n\t\t<title>/</title>\n\t\t<meta charset="utf-8">\n\t</head>\n\t<body>\n'
  printf '\t\t<header>\n\t\t\t<div class="eyebrow">Folder path</div>\n\t\t\t<h1><a href="../">/</a>\n'
  printf '\t\t\t\t<a class="zip-root" href="?download=zip" title="Download root as .zip"><svg><use href="#zip-folder"></use></svg></a>\n\t\t\t</h1>\n\t\t</header>\n'
  printf '\t\t<main>\n\t\t\t<div class="card">\n\t\t\t\t<div id="summary">\n'
  printf '\t\t\t\t\t<button class="toggle" id="toggle-dirs" aria-pressed="true"><svg><use href="#folder"></use></svg><b id="ndirs">%s</b> directories</button>\n' "$dirs"
  printf '\t\t\t\t\t<button class="toggle" id="toggle-files" aria-pressed="true"><svg><use href="#file"></use></svg><b id="nfiles">%s</b> files</button>\n' "$files"
  printf '\t\t\t\t</div>\n\t\t\t\t<div class="listing">\n\t\t\t\t\t<table aria-describedby="summary">\n\t\t\t\t\t\t<thead>\n\t\t\t\t\t\t\t<tr>\n'
  printf '\t\t\t\t\t\t\t\t<th class="name" data-key="name"><a href="" onclick="return sortBy(this.parentNode)">Name</a></th>\n'
  printf '\t\t\t\t\t\t\t</tr>\n\t\t\t\t\t\t</thead>\n\t\t\t\t\t\t<tbody>\n'
  printf '\t\t\t\t\t\t\t<tr class="goup"><td class="name"><a href="..">Go up</a></td><td class="size">&mdash;</td><td class="time">&mdash;</td></tr>\n'
  for e in "$@"; do
    case "$e" in
    */)
      printf '\t\t\t\t\t\t\t<tr class="file dir" data-size="0" data-time="2026-11-09 03:00:00 +0000 UTC">\n'
      printf '\t\t\t\t\t\t\t\t<td class="name"><svg><use href="#folder"></use></svg><a href="./%s">%s</a>\n' "$e" "$e"
      printf '\t\t\t\t\t\t\t\t\t<a class="zip" href="./%s?download=zip" title="Download folder as .zip"><svg><use href="#zip-folder"></use></svg></a>\n' "$e"
      printf '\t\t\t\t\t\t\t\t</td>\n\t\t\t\t\t\t\t\t<td class="size">&mdash;</td>\n'
      ;;
    *)
      printf '\t\t\t\t\t\t\t<tr class="file" data-size="42" data-time="2026-11-09 03:00:00 +0000 UTC">\n'
      printf '\t\t\t\t\t\t\t\t<td class="name"><svg><use href="#file"></use></svg><a href="./%s">%s</a>\n' "$e" "$e"
      printf '\t\t\t\t\t\t\t\t</td>\n\t\t\t\t\t\t\t\t<td class="size"><size>42</size></td>\n'
      ;;
    esac
    printf '\t\t\t\t\t\t\t\t<td class="time"><time datetime="2026-11-09 03:00:00 +0000 UTC">2026-11-09 03:00:00 &#43;0000 UTC</time></td>\n\t\t\t\t\t\t\t</tr>\n'
  done
  printf '\t\t\t\t\t\t\t<tr class="empty" hidden=""><td colspan="3"></td></tr>\n'
  printf '\t\t\t\t\t\t</tbody>\n\t\t\t\t\t</table>\n\t\t\t\t</div>\n\t\t\t</div>\n\t\t</main>\n\t</body>\n</html>\n'
}
# The template a scenario's indexes come from: index (v1.75.2) or index_v176.
index_fn=index

cadence_md() { # <engineer cell> [improver cell] — an AGENTS.md with the lane's cadence row
  printf '# AGENTS.md\n\n### Cadence & focus\n\n| Lane | Agentic Engineer | Agent Improver |\n|---|---|---|\n'
  printf '| **Claude** — `claude/*`, hourly at `:50` | Every hour at `:20` and `:50` | 00:00, 06:00, 12:00, 18:00 |\n'
  printf '| **kagent** — `kagent/*` | %s | %s |\n\n### Durable memory\n' "$1" "${2:-—}"
}

# timed_report <file> <started> <ended> [outcome] — metadata as written by the harness.
timed_report() {
  printf '# kagent run\n\n- Started: %s\n- Ended: %s\n- Outcome: %s\n' "$2" "$3" "${4:-completed}" >"$1"
}

# scenario <name> — a store with two finished runs, the newer one complete, and a scheduled row.
scenario() {
  FAKE="$tmp/$1"
  export FAKE
  mkdir -p "$FAKE"
  "$index_fn" memory/ runs/ >"$FAKE/_root"
  "$index_fn" 2026-11-09/ 2026-11-08/ >"$FAKE/runs_"
  "$index_fn" report.md transcript.jsonl >"$FAKE/runs_2026-11-09_"
  "$index_fn" report.md transcript.jsonl >"$FAKE/runs_2026-11-08_"
  timed_report "$FAKE/runs_2026-11-09_report.md" 2026-11-09T10:00:00Z 2026-11-09T11:00:00Z
  printf '\n## Result\n\nshipped one PR\n' >>"$FAKE/runs_2026-11-09_report.md"
  printf '{"type":"user","message":"run"}\n{"type":"assistant","message":"done"}\n' >"$FAKE/runs_2026-11-09_transcript.jsonl"
  timed_report "$FAKE/runs_2026-11-08_report.md" 2026-11-08T10:00:00Z 2026-11-08T11:00:00Z
  cadence_md '1 run/day' >"$FAKE/AGENTS.md"
}

run() { # <reader arguments...>
  set +e
  KUBECTL="$tmp/kubectl" bash "$reader" "$@" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out=$(cat "$tmp/out")
  err=$(cat "$tmp/err")
}
live() { run liveness --agents-md "$FAKE/AGENTS.md" --today "${TODAY:-2026-11-10}" "$@"; }

# expect <label> <rc> <stdout fragment or -> [stderr fragment]
expect() {
  asserts=$((asserts + 1))
  if [ "$rc" -ne "$2" ]; then
    note_fail "$1: rc=$rc, want $2 (stdout: $out) (stderr: $err)"
    return 0
  fi
  if [ "$3" != - ] && ! grep -qF -- "$3" <<<"$out"; then
    note_fail "$1: stdout lacks '$3' (stdout: $out) (stderr: $err)"
    return 0
  fi
  if [ -n "${4:-}" ] && ! grep -qF -- "$4" <<<"$err"; then
    note_fail "$1: stderr lacks '$4' (stderr: $err)"
    return 0
  fi
  pass "$1"
}
# no_stdout <label> — a fail-closed path must print nothing a caller could read as a list or a file.
no_stdout() {
  asserts=$((asserts + 1))
  if [ -n "$out" ]; then note_fail "$1: stdout should be empty, got: $out"; else pass "$1"; fi
}
absent() { # <label> <text> — neither stream carries the text
  asserts=$((asserts + 1))
  if grep -qF -- "$2" <<<"$out$err"; then note_fail "$1: output carries '$2'"; else pass "$1"; fi
}
requests() { cat "$FAKE/requests" 2>/dev/null || true; }

no_store_requests() { # <label> <tag> — no request reached the store the tag names
  asserts=$((asserts + 1))
  if grep -qF -- " $2" <<<"$(requests)"; then note_fail "$1: $(requests)"; else pass "$1"; fi
}
store_requests() { # <label> <tag> — a request reached the store the tag names
  asserts=$((asserts + 1))
  if grep -qF -- " $2" <<<"$(requests)"; then pass "$1"; else note_fail "$1: $(requests)"; fi
}
# role_store <base> — a role store as the harness writes it: a root listing runs/ alone (memory is
# not served), one date, and one run with suffixed names only and its transcript gzipped.
role_store() {
  mkdir -p "$1"
  "$index_fn" runs/ >"$1/_root"
  "$index_fn" 2026-11-09/ >"$1/runs_"
  "$index_fn" report-161500.md transcript-161500.jsonl.gz >"$1/runs_2026-11-09_"
  timed_report "$1/runs_2026-11-09_report-161500.md" 2026-11-09T16:15:00Z 2026-11-09T16:45:00Z
  printf '{"timestamp":"2026-11-09T16:15:01Z","type":"session_meta","payload":{}}\n' |
    gzip -c >"$1/runs_2026-11-09_transcript-161500.jsonl.gz"
}
# exact_request <label> <request line> — that exact request reached a store
exact_request() {
  asserts=$((asserts + 1))
  if grep -qxF -- "$2" <<<"$(requests)"; then pass "$1"; else note_fail "$1: $(requests)"; fi
}
no_exact_request() { # <label> <request line> — that exact request never reached a store
  asserts=$((asserts + 1))
  if grep -qxF -- "$2" <<<"$(requests)"; then note_fail "$1: $(requests)"; else pass "$1"; fi
}
REFUSED='Error from server (Forbidden): services "agent-improver-lane-store-reader" is forbidden: User "system:serviceaccount:agentic-engineer:sandbox" cannot get resource "services/proxy" at https://192.0.2.10:6443'

echo "kagent-lane-runs.sh"
bash -n "$reader" || note_fail "the reader does not parse"
[ -x "$reader" ] || note_fail "the reader is not executable"

# ── usage ─────────────────────────────────────────────────────────────────────
scenario usage
run
expect "no mode is a usage error" 2 - "a mode is required"
run fetch
expect "an unknown mode is a usage error" 2 - "unknown mode"
run list --bogus 's3cr3t-value'
expect "an unknown argument is a usage error" 2 - "unknown argument"
absent "an unknown argument's value is never echoed" 's3cr3t-value'
run report
expect "report needs a run date" 2 - "needs a run date"
run report ../../etc
expect "a run date that is not a date is refused" 2 - "real date"
run transcript 2026-02-30
expect "an impossible calendar date is refused" 2 - "real date"
run liveness --max-age-days 0
expect "a zero age window is refused" 2 - "at least 1"
run liveness --today 2026-13-01
expect "an impossible --today is refused" 2 - "real date"
asserts=$((asserts + 1))
if [ -z "$(requests)" ]; then pass "no usage error reads the store"; else note_fail "a usage error read the store: $(requests)"; fi
run --help
expect "help prints the usage" 0 "USAGE"

# ── list ──────────────────────────────────────────────────────────────────────
scenario list-healthy
run list
expect "list prints the run dates" 0 "2026-11-08"
asserts=$((asserts + 1))
if [ "$out" = "$(printf '2026-11-08\n2026-11-09')" ]; then
  pass "list prints every run once, oldest first"
else note_fail "list order or content: $out"; fi
asserts=$((asserts + 1))
if [ "$(requests)" = "$(printf -- '--request-timeout=30s \n--request-timeout=30s runs/')" ]; then
  pass "list reads only the root and runs/ indexes, each with a request timeout"
else note_fail "list requests: $(requests)"; fi

scenario list-context
run list --context prod-ctx
expect "an explicit --context is used as given" 0 "2026-11-09"
touch "$FAKE/config.fail"
run list --context prod-ctx
expect "an explicit --context does not need the kubeconfig" 0 "2026-11-09"
run list
expect "no resolvable prod context is UNKNOWN" 2 - "(store-no-prod-context)"
no_stdout "no resolvable prod context prints no list"

scenario list-no-runs-folder
index memory/ >"$FAKE/_root"
run list
expect "a root index without runs/ is an empty list" 0 - "holds no run yet"
no_stdout "a root index without runs/ prints no date"

scenario list-empty-runs
index >"$FAKE/runs_"
run list
expect "an empty runs/ index is an empty list" 0 - "holds no run yet"
no_stdout "an empty runs/ index prints no date"

# Each kubectl failure class, with an address in kubectl's text that must never be printed.
for case_ in \
  "refused|Error from server (Forbidden): services \"lane-store-reader\" is forbidden: User \"oidc:x\" cannot get resource \"services/proxy\" at https://192.0.2.10:6443" \
  "unreachable|Unable to connect to the server: dial tcp 192.0.2.10:6443: i/o timeout" \
  "unavailable|Error from server (ServiceUnavailable): no endpoints available for service \"lane-store-reader\" (192.0.2.10)" \
  "not-found|Error from server (NotFound): the server could not find the requested resource (192.0.2.10)" \
  "unauthenticated|error: You must be logged in to the server (Unauthorized) 192.0.2.10" \
  "failed|error: something new happened at 192.0.2.10"; do
  class=${case_%%|*}
  scenario "list-root-$class"
  printf '%s\n' "${case_#*|}" >"$FAKE/_root.err"
  run list
  expect "a $class root read is UNKNOWN" 2 - "(store-$class)"
  no_stdout "a $class root read prints no list"
  absent "a $class root read never prints kubectl's address" "192.0.2.10"
done

scenario list-runs-refused
printf 'Error from server (Forbidden): forbidden\n' >"$FAKE/runs_.err"
run list
expect "a refused runs/ read is UNKNOWN" 2 - "(runs-refused)"
no_stdout "a refused runs/ read prints no list"

scenario list-missing-root
rm "$FAKE/_root"
run list
expect "a store root the reader cannot find is UNKNOWN, not an empty store" 2 - "(store-not-found)"

# The API server's own 404 (the reader Service or its namespace is missing) is its own class, never a
# missing file: a caller counts a missing file as a report not written yet.
scenario list-missing-service
printf '%s\n' 'Error from server (NotFound): services "agentic-engineer-lane-store-reader" not found (192.0.2.10)' >"$FAKE/ALL.err"
run list
expect "a missing reader Service is UNKNOWN by its own class" 2 - "(store-service-not-found)"
absent "a missing reader Service never prints kubectl's address" "192.0.2.10"
run report 2026-11-09/161500
expect "a missing reader Service's report read is not a missing file" 2 - \
  "runs/2026-11-09/report-161500.md could not be read from the agentic-engineer store (service-not-found)"
: >"$FAKE/requests"
run transcript 2026-11-09/161500
expect "a missing reader Service's transcript read is not a missing file" 2 - "(service-not-found)"
no_exact_request "a missing reader Service is not asked again for a plain transcript" \
  "--request-timeout=300s runs/2026-11-09/transcript-161500.jsonl"
printf '%s\n' 'Error from server (NotFound): namespaces "agentic-engineer" not found' >"$FAKE/ALL.err"
run list
expect "a missing namespace is UNKNOWN by the same class" 2 - "(store-service-not-found)"
printf '%s\n' 'Error from server (NotFound): something else "x" not found' >"$FAKE/ALL.err"
run list
expect "a NotFound of another shape is UNKNOWN, never a missing file" 2 - "(store-failed)"

scenario list-not-an-index
printf '{"kind":"Status","status":"Failure","message":"no"}\n' >"$FAKE/_root"
run list
expect "a root page that is not an rclone index is UNKNOWN" 2 - "(store-index-unparseable)"
no_stdout "a root page that is not an index prints no list"

scenario list-truncated
index 2026-11-09/ 2026-11-08/ | awk '/<\/tbody>/ { exit } { print }' >"$FAKE/runs_"
run list
expect "a runs/ index cut off before its end is UNKNOWN" 2 - "(runs-index-unparseable)"
no_stdout "a cut-off runs/ index prints no partial list"

scenario list-row-without-link
index 2026-11-09/ | awk '{ print } /<tbody>/ { print "<tr class=\"file\"><td>renamed markup</td></tr>" }' >"$FAKE/runs_"
run list
expect "an entry row without a name link is UNKNOWN" 2 - "(runs-index-unparseable)"

scenario list-stray-entry
index 2026-11-09/ notes.txt latest/ >"$FAKE/runs_"
run list
expect "runs/ holding entries that are not run folders is UNKNOWN" 2 - "(runs-index-holds-2-entries-that-are-not-run-folders)"
no_stdout "a runs/ index with stray entries prints no partial list"

scenario list-rows
index 2026-11-09/ 2026-11-08/ rows/ >"$FAKE/runs_"
run list
expect "the folder of the runs' short rows is not a run" 0 "2026-11-09"
absent "the rows' folder is not listed" "rows"

scenario list-rows-as-file
index 2026-11-09/ rows >"$FAKE/runs_"
run list
expect "a file in the place of the rows' folder is UNKNOWN" 2 - "(runs-index-holds-1-entries-that-are-not-run-folders)"

scenario list-bad-date
index 2026-11-09/ 2026-02-30/ >"$FAKE/runs_"
run list
expect "an impossible run date folder is UNKNOWN" 2 - "not-run-folders"

scenario list-date-as-file
index 2026-11-09 >"$FAKE/runs_"
run list
expect "a run date that is a file, not a folder, is UNKNOWN" 2 - "not-run-folders"

# ── rclone v1.76 index ────────────────────────────────────────────────────────
# devantler-tech/platform#6220 moved the store to rclone v1.76.0, whose template renamed both markers
# the earlier reader counted. Both counts fell to 0, matched, and the live store, holding three runs,
# read as holding none.
index_fn=index_v176
scenario v176-list
run list
expect "a v1.76 index lists the run dates" 0 "2026-11-08"
asserts=$((asserts + 1))
if [ "$out" = "$(printf '2026-11-08\n2026-11-09')" ]; then
  pass "a v1.76 index lists every run once, without its ./ prefix"
else note_fail "v1.76 list order or content: $out"; fi

scenario v176-files
run report 2026-11-09
expect "a v1.76 run folder serves its report" 0 "shipped one PR"
live
expect "a v1.76 store reads as PRODUCING" 0 "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=1 transcript=present"

scenario v176-empty-runs
index_v176 >"$FAKE/runs_"
run list
expect "an empty v1.76 runs/ index is an empty list" 0 - "holds no run yet"
no_stdout "an empty v1.76 runs/ index prints no date"

# Without the page's own counts, only the row rule can catch rows the reader does not know.
scenario v176-unknown-rows
index_v176 2026-11-09/ 2026-11-08/ | grep -v -e 'id="ndirs"' -e 'id="nfiles"' |
  sed 's/<tr class="file dir"/<tr class="entry dir"/' >"$FAKE/runs_"
run list
expect "entry rows of a shape the reader does not know are UNKNOWN, never an empty list" 2 - "(runs-index-unparseable)"
no_stdout "rows of an unknown shape print no list"

scenario v176-unknown-root-rows
index_v176 memory/ runs/ | grep -v -e 'id="ndirs"' -e 'id="nfiles"' |
  sed 's/<tr class="file dir"/<tr class="entry dir"/' >"$FAKE/_root"
run list
expect "a root index of rows the reader does not know is UNKNOWN, never a store with no run" 2 - "(store-index-unparseable)"
absent "a root index of unknown rows is not reported as empty" "holds no run yet"

scenario v176-count-mismatch
index_v176 2026-11-09/ 2026-11-08/ | sed 's|<b id="ndirs">2</b>|<b id="ndirs">3</b>|' >"$FAKE/runs_"
run list
expect "entries that do not add up to the page's own counts are UNKNOWN" 2 - "(runs-index-unparseable)"

scenario v176-one-count
index_v176 2026-11-09/ 2026-11-08/ | grep -v 'id="nfiles"' >"$FAKE/runs_"
run list
expect "a page stating only one of its two counts is UNKNOWN" 2 - "(runs-index-unparseable)"

scenario v176-second-link
index_v176 2026-11-09/ | sed 's|<a href="./2026-11-09/">2026-11-09/</a>|&<a href="./2026-11-07/">x</a>|' >"$FAKE/runs_"
run list
expect "an entry row with two name links is UNKNOWN" 2 - "(runs-index-unparseable)"

# Rows are found by their lowercase tags: a row tag in another case must fail the page, never be
# skipped. Without counts, nothing else would notice the row it hides.
scenario v176-uppercase-only
index_v176 memory/ runs/ | grep -v -e 'id="ndirs"' -e 'id="nfiles"' |
  sed 's/<tr class="file dir"/<TR class="file dir"/' >"$FAKE/_root"
run list
expect "a root index whose entry rows are uppercase is UNKNOWN, never an empty store" 2 - "(store-index-unparseable)"
absent "uppercase rows are not reported as no run" "holds no run yet"

scenario v176-uppercase-mixed
index_v176 2026-11-09/ 2026-11-08/ | grep -v -e 'id="ndirs"' -e 'id="nfiles"' |
  awk '/<tr class="file dir"/ && ++seen == 2 { sub(/<tr /, "<TR ") } { print }' >"$FAKE/runs_"
run list
expect "an uppercase entry row beside a lowercase one is UNKNOWN, never a shorter list" 2 - "(runs-index-unparseable)"
no_stdout "a page with one uppercase row prints no partial list"

# Only one table body is read, so a page with two must fail rather than lose the second one's rows.
scenario v176-second-body
index_v176 memory/ runs/ | grep -v -e 'id="ndirs"' -e 'id="nfiles"' |
  awk '{ print } /<tr class="goup">/ { print "</tbody><tbody>" }' >"$FAKE/_root"
[ "$(grep -c '<tbody>' "$FAKE/_root")" = 2 ] || note_fail "the two-body fixture does not hold two table bodies"
run list
expect "a root index with a second table body is UNKNOWN, never a store with no run" 2 - "(store-index-unparseable)"
absent "a second table body is not reported as no run" "holds no run yet"

# The placeholder row holds no anchor at all: a link in it, whatever its attribute order, is not
# an empty folder.
scenario v176-link-in-placeholder
index_v176 | sed 's|<tr class="empty" hidden=""><td colspan="3"></td></tr>|<tr class="empty" hidden=""><td colspan="3"><a class="name" href="./2026-11-09/">2026-11-09/</a></td></tr>|' >"$FAKE/runs_"
grep -qF 'a class="name" href="./2026-11-09/"' "$FAKE/runs_" || note_fail "the placeholder fixture did not take its link"
run list
expect "a placeholder row holding a link is UNKNOWN, never an empty runs/" 2 - "(runs-index-unparseable)"

# Every anchor in a row is accounted for, whatever its attribute order: one written class-first
# must not hide an entry where the reader does not look for one.
scenario v176-link-in-goup
index_v176 | grep -v -e 'id="ndirs"' -e 'id="nfiles"' |
  sed 's|<a href="..">Go up</a>|<a href="..">Go up</a><a class="name" href="./runs/">runs/</a>|' >"$FAKE/_root"
grep -qF '<a class="name" href="./runs/">' "$FAKE/_root" || note_fail "the Go up fixture did not take its second link"
run list
expect "a Go up row holding a second, class-first link is UNKNOWN, never a store with no run" 2 - "(store-index-unparseable)"
absent "a link hidden in the Go up row is not reported as no run" "holds no run yet"

scenario v176-link-beside-entry
index_v176 2026-11-09/ | grep -v -e 'id="ndirs"' -e 'id="nfiles"' |
  sed 's|<a href="./2026-11-09/">2026-11-09/</a>|&<a class="name" href="./2026-11-08/">2026-11-08/</a>|' >"$FAKE/runs_"
grep -qF '<a class="name" href="./2026-11-08/">' "$FAKE/runs_" || note_fail "the entry fixture did not take its second link"
run list
expect "an entry row holding a second, class-first link is UNKNOWN, never a shorter list" 2 - "(runs-index-unparseable)"
no_stdout "an entry row hiding a second link prints no partial list"

# A zip link must download the folder its row names: one pointing elsewhere hides an entry.
scenario v176-zip-elsewhere
index_v176 memory/ | sed 's|<a class="zip" href="./memory/?download=zip"|<a class="zip" href="./runs/"|' >"$FAKE/_root"
grep -qF '<a class="zip" href="./runs/"' "$FAKE/_root" || note_fail "the zip fixture did not take its new target"
run list
expect "a zip link to another folder is UNKNOWN, never a store with no run" 2 - "(store-index-unparseable)"
absent "a folder hidden behind a zip link is not reported as no run" "holds no run yet"

# A count the page states in markup the reader does not know is unreadable, not absent.
scenario v176-count-markup
index_v176 2026-11-09/ 2026-11-08/ | sed -e 's|<b id="ndirs">2</b>|<b class="total" id="ndirs">3</b>|' \
  -e 's|<b id="nfiles">0</b>|<b class="total" id="nfiles">0</b>|' >"$FAKE/runs_"
grep -qF '<b class="total" id="ndirs">3</b>' "$FAKE/runs_" || note_fail "the count fixture did not take its new markup"
run list
expect "counts in markup the reader does not know are UNKNOWN, never trusted as absent" 2 - "(runs-index-unparseable)"
no_stdout "unreadable counts print no list"
index_v176 2026-11-09/ 2026-11-08/ | sed -e "s|<b id=\"ndirs\">2</b>|<b id='ndirs'>3</b>|" \
  -e "s|<b id=\"nfiles\">0</b>|<b id='nfiles'>0</b>|" >"$FAKE/runs_"
grep -qF "<b id='ndirs'>3</b>" "$FAKE/runs_" || note_fail "the count fixture did not take its single quotes"
run list
expect "counts with single-quoted ids are UNKNOWN, never trusted as absent" 2 - "(runs-index-unparseable)"

# Counts are looked for only above the table body: an entry named after one is just an entry.
index_fn=index
scenario count-named-entries
index memory/ runs/ nfiles.txt ndirs/ >"$FAKE/_root"
run list
expect "a count-less v1.75 root with entries named nfiles.txt and ndirs/ still lists its runs" 0 "2026-11-08"
index_fn=index_v176

# Outside its rows the table body holds only whitespace: markup there is not an empty folder.
scenario v176-markup-between-rows
index_v176 | grep -v -e 'id="ndirs"' -e 'id="nfiles"' |
  awk '{ print } /<tr class="goup">/ { print "<td><a href=\"./runs/\">runs/</a></td>" }' >"$FAKE/_root"
grep -qF '<td><a href="./runs/">runs/</a></td>' "$FAKE/_root" || note_fail "the fixture did not take its stray cell"
run list
expect "markup between a root index's rows is UNKNOWN, never a store with no run" 2 - "(store-index-unparseable)"
absent "markup between rows is not reported as no run" "holds no run yet"

scenario v176-markup-after-rows
index_v176 2026-11-09/ | awk '/<\/tbody>/ { print "<td><a href=\"./2026-11-08/\">2026-11-08/</a></td>" } { print }' >"$FAKE/runs_"
run list
expect "markup after an index's last row is UNKNOWN, never a shorter list" 2 - "(runs-index-unparseable)"
no_stdout "markup after the last row prints no partial list"

scenario v176-goup-elsewhere
index_v176 2026-11-09/ | sed 's|<a href="..">Go up</a>|<a href="../memory/">Go up</a>|' >"$FAKE/runs_"
run list
expect "a Go up row that links anywhere but .. is UNKNOWN" 2 - "(runs-index-unparseable)"
index_fn=index

# ── report / transcript ───────────────────────────────────────────────────────
scenario files
run report 2026-11-09
expect "report prints the run's report" 0 "shipped one PR"
asserts=$((asserts + 1))
if [ "$out" = "$(cat "$FAKE/runs_2026-11-09_report.md")" ]; then
  pass "report prints the file unchanged"
else note_fail "report content changed: $out"; fi
run transcript 2026-11-09
expect "transcript prints the run's transcript" 0 '{"type":"assistant","message":"done"}'
asserts=$((asserts + 1))
if grep -qxF -- '--request-timeout=300s runs/2026-11-09/transcript.jsonl' <<<"$(requests)"; then
  pass "a transcript read has the longer timeout a large file needs"
else note_fail "transcript request: $(requests)"; fi
run report 2026-11-07
expect "a missing run's report is UNKNOWN" 2 - "the run could not be found in the agentic-engineer store (run-folder-not-found)"
no_stdout "a missing run's report prints nothing"
run report 2026-11-07/090000
expect "a missing suffixed run's report is UNKNOWN" 2 - "runs/2026-11-07/report-090000.md could not be read from the agentic-engineer store (not-found)"
no_stdout "a missing suffixed run's report prints nothing"
printf '{"type":"user","message":"cut' >"$FAKE/runs_2026-11-08_transcript.jsonl.partial"
run transcript 2026-11-08
expect "a transcript read that fails part way is UNKNOWN" 2 - "(failed)"
no_stdout "a transcript read that fails part way prints none of it"

scenario multiple-runs
index report-161500.md transcript-090000.jsonl transcript-161500/ report.md \
  transcript-161500.jsonl transcript.jsonl >"$FAKE/runs_2026-11-09_"
timed_report "$FAKE/runs_2026-11-09_report-161500.md" 2026-11-09T16:15:00Z 2026-11-09T16:45:00Z
printf '\n## Result\n\nevening report\n' >>"$FAKE/runs_2026-11-09_report-161500.md"
printf 'evening transcript\n' >"$FAKE/runs_2026-11-09_transcript-161500.jsonl"
index agent-b123.jsonl agent-a456.jsonl >"$FAKE/runs_2026-11-09_transcript-161500_"
printf 'evening subagent transcript\n' >"$FAKE/runs_2026-11-09_transcript-161500_agent-a456.jsonl"
run list 2026-11-09
expect "list for a date includes every run in chronological order" 0 \
  "$(printf '2026-11-09\n2026-11-09/090000\n2026-11-09/161500')"
run report 2026-11-09/161500
expect "report can select a later run" 0 "evening report"
run transcript 2026-11-09/161500
expect "transcript can select a later run" 0 "evening transcript"
run subagents 2026-11-09/161500
expect "the selected run lists its subagent files" 0 "$(printf 'agent-a456.jsonl\nagent-b123.jsonl')"
run transcript 2026-11-09/161500 --subagent agent-a456.jsonl
expect "transcript can select a later run's subagent" 0 "evening subagent transcript"
run transcript 2026-11-09/246000
expect "an invalid run time is a usage error" 2 - "real UTC time"
run transcript 2026-11-09/161500 --subagent ../report.md
expect "a subagent selector cannot leave the transcript folder" 2 - "subagent filename"
live
expect "liveness reads a completed later run" 0 "PRODUCING newest=2026-11-09/161500"
index transcript-171500.jsonl report-161500.md transcript-161500.jsonl report.md \
  transcript.jsonl >"$FAKE/runs_2026-11-09_"
live
expect "a later transcript without a report leaves the earlier completion as evidence" 0 \
  "latest_outcome=no-report last_completed=2026-11-09/161500"

scenario malformed-run-entry
index report.md transcript-246000.jsonl >"$FAKE/runs_2026-11-09_"
run list 2026-11-09
expect "dated listing refuses an invalid run time in the store" 2 - "run-folder-index-unparseable"
no_stdout "dated listing prints no run from a malformed index"
live
expect "liveness refuses an invalid run time in the store" 2 "UNKNOWN reason=run-folder-index-unparseable"

# ── the stores (monorepo#5335) ────────────────────────────────────────────────
# Every provider's runs land in their role's store, and the two role stores are the only stores:
# the lane's first store is retired.
scenario stores
run list --store bogus
expect "an unknown store is a usage error" 2 - "--store needs one of"
run list --store first
expect "the retired first store is a usage error" 2 - "--store needs one of"
run list --store
expect "--store without a value is a usage error" 2 - "--store needs one of"
run list --store agentic-engineer --store agent-improver
expect "two stores are a usage error" 2 - "--store needs one of"
run liveness --store agent-improver --agents-md "$FAKE/AGENTS.md"
expect "liveness refuses --store, since it reads every role store" 2 - "liveness reads every role store"
asserts=$((asserts + 1))
if [ -z "$(requests)" ]; then pass "a --store usage error reads no store"; else note_fail "a --store usage error read: $(requests)"; fi
role_store "$FAKE/improver"
run list
expect "list with no --store lists the agentic-engineer store" 0 "$(printf '2026-11-08\n2026-11-09')"
no_store_requests "the default store is the engineer's alone" "improver:"
run list --store agent-improver
expect "--store agent-improver lists that store's dates" 0 "2026-11-09"
asserts=$((asserts + 1))
if [ "$out" = 2026-11-09 ]; then pass "a role store whose root lists runs/ alone lists its dates"; else note_fail "agent-improver list: $out"; fi
store_requests "--store agent-improver reads the agent-improver reader" "improver:runs/"
run list 2026-11-09 --store agent-improver
expect "a role store lists a date's suffixed runs" 0 "2026-11-09/161500"
run transcript 2026-11-09/161500 --store agent-improver
expect "--store reaches a role store's transcript" 0 '"type":"session_meta"'
asserts=$((asserts + 1))
if [ "$out" = '{"timestamp":"2026-11-09T16:15:01Z","type":"session_meta","payload":{}}' ]; then
  pass "a gzipped transcript is printed decompressed"
else note_fail "gzipped transcript output: $out"; fi
exact_request "a role store's transcript is read by its gzipped name" \
  "--request-timeout=300s improver:runs/2026-11-09/transcript-161500.jsonl.gz"
no_exact_request "a gzipped transcript is not read again by its plain name" \
  "--request-timeout=300s improver:runs/2026-11-09/transcript-161500.jsonl"

scenario role-store-refused
role_store "$FAKE/improver"
printf '%s\n' "$REFUSED" >"$FAKE/improver/ALL.err"
run list --store agent-improver
expect "a refused role store is UNKNOWN, never an empty list" 2 - "the agent-improver store could not be listed (store-refused)"
no_stdout "a refused role store prints no list"
absent "a refused role store never prints kubectl's address" "192.0.2.10"
absent "a refused role store is not reported as empty" "holds no run yet"
run report 2026-11-09/161500 --store agent-improver
expect "a refused role store's report is UNKNOWN" 2 - "(refused)"
no_stdout "a refused role store prints no report"
run subagents 2026-11-09/161500 --store agent-improver
expect "a refused role store's subagents are UNKNOWN, never none" 2 - "(run-folder-refused)"

# A bare date selects the date's first run, also where every run has a suffixed name, as in a
# role store: never a read of a bare name that store does not have.
scenario bare-date
index report-161500.md transcript-161500.jsonl transcript-161500/ report-090000.md \
  transcript-090000.jsonl >"$FAKE/runs_2026-11-09_"
printf 'morning report\n' >"$FAKE/runs_2026-11-09_report-090000.md"
printf 'morning transcript\n' >"$FAKE/runs_2026-11-09_transcript-090000.jsonl"
index agent-c789.jsonl >"$FAKE/runs_2026-11-09_transcript-161500_"
run report 2026-11-09
expect "a bare date on a day of suffixed runs selects its first run's report" 0 "morning report"
run transcript 2026-11-09
expect "a bare date on a day of suffixed runs selects its first run's transcript" 0 "morning transcript"
no_store_requests "a bare date never reads a bare name the day does not list" "runs/2026-11-09/report.md"
run subagents 2026-11-09
expect "a bare date's first run, which has no subagent folder, lists none" 0 -
no_stdout "a first run without a subagent folder prints no subagent"
run subagents 2026-11-09/161500
expect "a suffixed selector still reaches a later run's subagents" 0 "agent-c789.jsonl"
index >"$FAKE/runs_2026-11-08_"
run report 2026-11-08
expect "a bare date on a day that lists no run is UNKNOWN" 2 - "(run-not-listed)"
no_stdout "a day without runs prints no report"

# A role store saves transcripts gzipped (`.jsonl.gz`, its subagents' too). They are printed
# decompressed and only whole; a run's plain `.jsonl` is read only when it has no gzipped one.
scenario gzip
index report-161500.md transcript-161500.jsonl.gz transcript-161500/ report-090000.md \
  transcript-090000.jsonl >"$FAKE/runs_2026-11-09_"
printf '# kagent run 2026-11-09 16:15:00Z\n\n- Harness: claude-code\n- Outcome: failed: the run lost its role'"'"'s memory\n' \
  >"$FAKE/runs_2026-11-09_report-161500.md"
printf '{"type":"user","message":"evening"}\n' | gzip -c >"$FAKE/runs_2026-11-09_transcript-161500.jsonl.gz"
index agent-d1e2.jsonl.gz >"$FAKE/runs_2026-11-09_transcript-161500_"
printf '{"type":"user","message":"subagent"}\n' | gzip -c >"$FAKE/runs_2026-11-09_transcript-161500_agent-d1e2.jsonl.gz"
printf 'morning plain transcript\n' >"$FAKE/runs_2026-11-09_transcript-090000.jsonl"
run list 2026-11-09
expect "a gzipped transcript is evidence of its run" 0 "$(printf '2026-11-09/090000\n2026-11-09/161500')"
# A run that has uploaded only its gzipped transcript so far, with no report and no subagent
# folder, is listed too. Exact: `expect` matches any one line of a many-line fragment.
index report-161500.md transcript-161500.jsonl.gz transcript-161500/ report-090000.md \
  transcript-090000.jsonl transcript-200000.jsonl.gz >"$FAKE/runs_2026-11-09_"
run list 2026-11-09
asserts=$((asserts + 1))
if [ "$out" = "$(printf '2026-11-09/090000\n2026-11-09/161500\n2026-11-09/200000')" ]; then
  pass "a run listed only by its gzipped transcript is listed"
else note_fail "a run listed only by its gzipped transcript is listed: $out"; fi
index report-161500.md transcript-161500.jsonl.gz transcript-161500/ report-090000.md \
  transcript-090000.jsonl >"$FAKE/runs_2026-11-09_"
run transcript 2026-11-09/161500
expect "a gzipped transcript is read" 0 '{"type":"user","message":"evening"}'
asserts=$((asserts + 1))
if [ "$out" = '{"type":"user","message":"evening"}' ]; then
  pass "a gzipped transcript prints decompressed and nothing else"
else note_fail "gzipped transcript output: $out"; fi
run subagents 2026-11-09/161500
expect "a gzipped subagent transcript is listed by its stored name" 0 "agent-d1e2.jsonl.gz"
run transcript 2026-11-09/161500 --subagent agent-d1e2.jsonl.gz
expect "a gzipped subagent transcript prints decompressed" 0 '{"type":"user","message":"subagent"}'
index agent-d1e2.jsonl agent-d1e2.jsonl.gz >"$FAKE/runs_2026-11-09_transcript-161500_"
run subagents 2026-11-09/161500
expect "a subagent listed both plain and gzipped is UNKNOWN, never counted twice" 2 - \
  "(subagent-folder-index-unparseable)"
no_stdout "a subagent listed under two names prints no list"
index agent-d1e2.jsonl.gz >"$FAKE/runs_2026-11-09_transcript-161500_"
run transcript 2026-11-09/090000
expect "a run with only a plain transcript is still read" 0 "morning plain transcript"
exact_request "the gzipped name is asked for first" "--request-timeout=300s runs/2026-11-09/transcript-090000.jsonl.gz"
exact_request "the plain name is asked for when the gzipped one is not there" \
  "--request-timeout=300s runs/2026-11-09/transcript-090000.jsonl"
live
expect "a failed report with a gzipped transcript cannot establish liveness" 0 \
  "latest_outcome=failed last_completed=2026-11-08"
printf 'not gzip at all\n' >"$FAKE/runs_2026-11-09_transcript-161500.jsonl.gz"
run transcript 2026-11-09/161500
expect "a gzipped transcript that does not decompress is UNKNOWN" 2 - \
  "runs/2026-11-09/transcript-161500.jsonl.gz could not be read from the agentic-engineer store (gzip-unreadable)"
no_stdout "a gzipped transcript that does not decompress prints nothing"
seq 1 2000 | gzip -c >"$tmp/whole.gz"
head -c 200 "$tmp/whole.gz" >"$FAKE/runs_2026-11-09_transcript-161500.jsonl.gz"
run transcript 2026-11-09/161500
expect "a cut-off gzipped transcript is UNKNOWN" 2 - "(gzip-unreadable)"
no_stdout "a cut-off gzipped transcript prints none of it"
printf '%s\n' "$REFUSED" >"$FAKE/runs_2026-11-09_transcript-161500.jsonl.gz.err"
run transcript 2026-11-09/161500
expect "a refused gzipped transcript is UNKNOWN, with no plain-name retry" 2 - \
  "runs/2026-11-09/transcript-161500.jsonl.gz could not be read from the agentic-engineer store (refused)"
no_exact_request "a refused gzipped transcript is not retried by its plain name" \
  "--request-timeout=300s runs/2026-11-09/transcript-161500.jsonl"

# ── liveness across the role stores (monorepo#5335) ───────────────────────────
scenario live-improver
cadence_md '18 runs/day' '4 runs/day' >"$FAKE/AGENTS.md"
role_store "$FAKE/improver"
live
expect "the engineer store decides and the improver's state follows" 0 \
  "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=1 transcript=present improver=PRODUCING improver_newest=2026-11-09/161500 improver_age_days=1 improver_transcript=present"
store_requests "liveness reads the agent-improver store" "improver:runs/"
cadence_md '25 runs/day' '6 runs/day + 1 run/week' >"$FAKE/AGENTS.md"
live
expect "an improver cell with a weekly part still judges the improver store" 0 \
  "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=1 transcript=present improver=PRODUCING improver_newest=2026-11-09/161500"
cadence_md '18 runs/day' '4 runs/day' >"$FAKE/AGENTS.md"
printf '%s\n' "$REFUSED" >"$FAKE/improver/ALL.err"
live
expect "a refused improver store is reported and leaves the engineer verdict" 0 \
  "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=1 transcript=present improver=UNKNOWN improver_reason=store-refused"
absent "a refused improver store never prints kubectl's address" "192.0.2.10"
rm "$FAKE/improver/ALL.err"
index 2026-11-05/ >"$FAKE/improver/runs_"
live
expect "an overdue improver store is reported as such" 0 \
  "improver=NOT-PRODUCING improver_reason=overdue improver_newest=2026-11-05 improver_age_days=5 improver_max_age_days=2"
index >"$FAKE/improver/runs_"
live
expect "an improver store with no run yet is UNKNOWN for the improver only" 0 "improver=UNKNOWN improver_reason=no-run-yet"
printf '%s\n' "$REFUSED" >"$FAKE/ALL.err"
live
expect "a refused engineer store is UNKNOWN, never NOT-PRODUCING" 2 "KAGENT-LANE=UNKNOWN reason=store-refused improver="
absent "a refused engineer store never prints kubectl's address" "192.0.2.10"

# The OpenAI engineers work beside the Claude ones and keep their runs in a store of their own.
scenario live-openai
role_store "$FAKE/openai"
live
expect "the OpenAI engineers' state is reported after the improver's" 0 \
  "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=1 transcript=present improver=NOT-SCHEDULED openai=PRODUCING openai_newest=2026-11-09/161500"
store_requests "liveness reads the OpenAI engineers' store" "openai:runs/"
index 2026-11-05/ >"$FAKE/openai/runs_"
live
expect "an overdue OpenAI store is named and leaves the verdict" 0 "openai=NOT-PRODUCING openai_reason=overdue"
printf '%s\n' "$REFUSED" >"$FAKE/openai/ALL.err"
live
expect "a refused OpenAI store is UNKNOWN and leaves the verdict" 0 "openai=UNKNOWN openai_reason=store-refused"

# The second Claude engineer works beside the first and keeps its runs in a store of its own.
scenario live-claude-2
role_store "$FAKE/claude-2"
live
expect "the second Claude engineer's state comes after the OpenAI engineers'" 0 "claude_2=PRODUCING claude_2_newest=2026-11-09/161500"
store_requests "liveness reads the second Claude engineer's store" "claude-2:runs/"
index 2026-11-05/ >"$FAKE/claude-2/runs_"
live
expect "an overdue second Claude store is named and leaves the verdict" 0 "claude_2=NOT-PRODUCING claude_2_reason=overdue"
printf '%s\n' "$REFUSED" >"$FAKE/claude-2/ALL.err"
live
expect "a refused second Claude store is UNKNOWN and leaves the verdict" 0 "claude_2=UNKNOWN claude_2_reason=store-refused"

# So does the second OpenAI engineer.
scenario live-openai-2
role_store "$FAKE/openai-2"
live
expect "the second OpenAI engineer's state comes last" 0 "openai_2=PRODUCING openai_2_newest=2026-11-09/161500"
store_requests "liveness reads the second OpenAI engineer's store" "openai-2:runs/"
index 2026-11-05/ >"$FAKE/openai-2/runs_"
live
expect "an overdue second OpenAI store is named and leaves the verdict" 0 "openai_2=NOT-PRODUCING openai_2_reason=overdue"
printf '%s\n' "$REFUSED" >"$FAKE/openai-2/ALL.err"
live
expect "a refused second OpenAI store is UNKNOWN and leaves the verdict" 0 "openai_2=UNKNOWN openai_2_reason=store-refused"

scenario live-no-improver
live
expect "a row without an improver schedule reads no improver store" 0 \
  "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=1 transcript=present improver=NOT-SCHEDULED"
no_store_requests "no improver schedule, no improver read" "improver:"

# ── cadence ───────────────────────────────────────────────────────────────────
scenario cadence
run cadence --agents-md "$FAKE/AGENTS.md"
expect "a scheduled row reads as one entry a day" 0 "engineer=1/day state=scheduled improver=none"
cadence_md '1 run/day; suspended' >"$FAKE/AGENTS.md"
run cadence --agents-md "$FAKE/AGENTS.md"
expect "a suspended row reads as one entry a day, suspended" 0 "engineer=1/day state=suspended improver=none"
run cadence
expect "the real AGENTS.md row is readable" 0 "/day state="
asserts=$((asserts + 1))
if grep -qxE 'engineer=[1-9][0-9]{0,2}/day state=(scheduled|suspended) improver=(none|[1-9][0-9]{0,2}/day(\+[1-6]/week)?)' <<<"$out"; then
  pass "the real AGENTS.md row reads as a daily engineer pace and an improver pace or none"
else note_fail "the real AGENTS.md row reads as: $out"; fi
for n in 2 3 9 10 19 20 24 25 30 39 40 48 49 99 100 999; do
  cadence_md "$n runs/day" >"$FAKE/AGENTS.md"
  run cadence --agents-md "$FAKE/AGENTS.md"
  expect "a row of $n runs a day is readable" 0 "engineer=$n/day state=scheduled improver=none"
done
cadence_md '3 runs/day; suspended' >"$FAKE/AGENTS.md"
run cadence --agents-md "$FAKE/AGENTS.md"
expect "a suspended row of several runs a day keeps its pace" 0 "engineer=3/day state=suspended improver=none"
for bad in '0 runs/day' '1 runs/day' '3 run/day' '1000 runs/day' '03 runs/day' '1.5 runs/day' \
  '-3 runs/day' '25 runs/day + 1 run/week' '1 run/week' '3 runs/day, then none' 'about 3 runs/day' '3 runs/week' '3 runs/day; suspended; suspended' '; suspended' '; suspended3 runs/day' \
  'Every hour at `:10`' '1 run/day; paused' '1 capped run/day; suspended' ''; do
  cadence_md "$bad" >"$FAKE/AGENTS.md"
  run cadence --agents-md "$FAKE/AGENTS.md"
  expect "an engineer cell of '$bad' is unreadable" 2 - "missing or unreadable"
  no_stdout "an unreadable engineer cell '$bad' prints no cadence"
done
cadence_md '1 run/day' '06:00' >"$FAKE/AGENTS.md"
run cadence --agents-md "$FAKE/AGENTS.md"
expect "an improver schedule on the kagent row is unreadable" 2 - "missing or unreadable"
# The improver cell sums the lane's improver schedules across its providers, as runs a day.
for n in 1 2 4 24 48 49 999; do
  if [ "$n" = 1 ]; then cell='1 run/day'; else cell="$n runs/day"; fi
  cadence_md '10 runs/day' "$cell" >"$FAKE/AGENTS.md"
  run cadence --agents-md "$FAKE/AGENTS.md"
  expect "an improver cell of '$cell' is readable" 0 "engineer=10/day state=scheduled improver=$n/day"
done
# Schedules that run on one weekday add a weekly part, after the daily one.
cadence_md '25 runs/day' '6 runs/day + 1 run/week' >"$FAKE/AGENTS.md"
run cadence --agents-md "$FAKE/AGENTS.md"
expect "an improver cell with one run a week is readable" 0 "engineer=25/day state=scheduled improver=6/day+1/week"
cadence_md '10 runs/day' '`1 run/day + 6 runs/week`' >"$FAKE/AGENTS.md"
run cadence --agents-md "$FAKE/AGENTS.md"
expect "an improver cell with several runs a week is readable" 0 "engineer=10/day state=scheduled improver=1/day+6/week"
# A weekly part alone is unreadable: liveness judges the improver store by a window of days.
for bad in '0 runs/day' '1 runs/day' '1000 runs/day' '2 runs/day; suspended' '00:00, 12:00' \
  '1 run/week' '2 runs/week' '1 run/week + 6 runs/day' '6 runs/day + 0 runs/week' '6 runs/day + 7 runs/week' \
  '6 runs/day + 1 runs/week' '6 runs/day + 2 run/week' '6 runs/day+1 run/week' '6 runs/day + 1 run/week + 1 run/week' \
  '1000 runs/day + 1 run/week' '6 runs/day + 1 run/month' '6 runs/day +  1 run/week'; do
  cadence_md '10 runs/day' "$bad" >"$FAKE/AGENTS.md"
  run cadence --agents-md "$FAKE/AGENTS.md"
  expect "an improver cell of '$bad' is unreadable" 2 - "missing or unreadable"
  no_stdout "an unreadable improver cell '$bad' prints no cadence"
done
# Two rows, both inside the cadence section and none outside it, so only the one-row rule can
# refuse this fixture. The insert lands just before the next heading, which ends the section.
cadence_md '1 run/day' >"$FAKE/AGENTS.md"
awk '/^### Durable memory/ { print "| **kagent** — `kagent/*` | 1 run/day; suspended | — |" } { print }' \
  "$FAKE/AGENTS.md" >"$FAKE/AGENTS.twice.md"
asserts=$((asserts + 1))
twice_shape=$(awk '/^### Durable memory/ { after = 1 }
  index($0, "**kagent**") { if (after) outside++; else inside++ }
  END { printf "inside=%d outside=%d", inside, outside }' "$FAKE/AGENTS.twice.md")
if [ "$twice_shape" = "inside=2 outside=0" ]; then
  pass "the two-row fixture holds two kagent rows, both in the cadence section"
else note_fail "the two-row fixture's kagent rows: $twice_shape, want inside=2 outside=0"; fi
run cadence --agents-md "$FAKE/AGENTS.twice.md"
expect "two kagent rows in the cadence section are unreadable" 2 - "missing or unreadable"
printf '### Cadence & focus\n\n| Lane | A | B |\n|---|---|---|\n\n### Elsewhere\n| **kagent** — `kagent/*` | 1 run/day | — |\n' \
  >"$FAKE/AGENTS.md"
run cadence --agents-md "$FAKE/AGENTS.md"
expect "a kagent row outside the cadence section is not the lane's schedule" 2 - "missing or unreadable"
run cadence --agents-md "$FAKE/no-such-AGENTS.md"
expect "a missing AGENTS.md is unreadable" 2 - "missing or unreadable"
no_stdout "a missing AGENTS.md prints no cadence"
: >"$FAKE/AGENTS.md"
run cadence --agents-md "$FAKE/AGENTS.md"
expect "an empty AGENTS.md is unreadable" 2 - "missing or unreadable"
no_stdout "an empty AGENTS.md prints no cadence"

# ── liveness ──────────────────────────────────────────────────────────────────
scenario live-healthy
live
expect "a recent complete run is PRODUCING" 0 "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=1 transcript=present"
TODAY=2026-11-11 live
expect "a run two UTC dates old is still PRODUCING by default" 0 "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=2"
TODAY=2026-11-12 live
expect "a run three UTC dates old is overdue" 1 "KAGENT-LANE=NOT-PRODUCING reason=overdue newest=2026-11-09 age_days=3 max_age_days=2"
TODAY=2026-11-11 live --max-age-days 1
expect "--max-age-days narrows the window" 1 "reason=overdue newest=2026-11-09 age_days=2 max_age_days=1"
TODAY=2026-11-09 live
expect "a run from today is PRODUCING" 0 "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=0"
TODAY=2026-11-08 live
expect "a newest run dated after today is UNKNOWN, not PRODUCING" 2 "KAGENT-LANE=UNKNOWN reason=newest-run-is-dated-after-today"

scenario live-newest-judged
# Completion on an earlier date still counts while it is within the age bound.
index report.md >"$FAKE/runs_2026-11-08_"
index transcript.jsonl >"$FAKE/runs_2026-11-09_"
live
expect "a newest run without a report can be backed by an older completion" 0 \
  "latest_outcome=no-report last_completed=2026-11-08"
live --max-age-days 1
expect "an older completion outside the age window cannot establish liveness" 1 \
  "KAGENT-LANE=NOT-PRODUCING reason=no-report newest=2026-11-09 age_days=1 transcript=present"

scenario live-empty-report
: >"$FAKE/runs_2026-11-09_report.md"
live --max-age-days 1
expect "an empty report is NOT-PRODUCING" 1 "KAGENT-LANE=NOT-PRODUCING reason=empty-report newest=2026-11-09"

scenario live-no-completion
index report-090000.md report-100000.md report-110000.md report-120000.md >"$FAKE/runs_2026-11-09_"
timed_report "$FAKE/runs_2026-11-09_report-090000.md" 2026-11-09T09:00:00Z 2026-11-09T09:00:04Z failed
timed_report "$FAKE/runs_2026-11-09_report-100000.md" 2026-11-09T10:00:00Z 2026-11-09T11:00:00Z cancelled
timed_report "$FAKE/runs_2026-11-09_report-110000.md" 2026-11-09T11:00:00Z 2026-11-09T11:10:00Z unfinished
timed_report "$FAKE/runs_2026-11-09_report-120000.md" 2026-11-09T12:00:00Z 2026-11-09T12:00:00Z
live --max-age-days 1
expect "failed, cancelled, unfinished and zero-duration reports do not establish liveness" 1 \
  "NOT-PRODUCING reason=pace-skip newest=2026-11-09/120000"
timed_report "$FAKE/runs_2026-11-09_report-090000.md" 2026-11-09T09:00:00Z 2026-11-09T09:00:10Z
live --max-age-days 1
expect "a short real completion counts behind newer unusable reports" 0 \
  "latest_outcome=pace-skip last_completed=2026-11-09/090000"
timed_report "$FAKE/runs_2026-11-09_report-090000.md" 2026-11-09T09:00:00Z 2026-11-09T09:00:10Z unrecognized
printf '\n## Text from the run\n\n- Outcome: completed\n' >>"$FAKE/runs_2026-11-09_report-090000.md"
live --max-age-days 1
expect "unrecognized metadata leaves the verdict unknown despite a completion claim in the body" 2 \
  "UNKNOWN reason=report-outcome-unknown newest=2026-11-09/120000"
timed_report "$FAKE/runs_2026-11-09_report-090000.md" 2026-11-09T09:00:10Z 2026-11-09T09:00:00Z
live --max-age-days 1
expect "a completion with reversed times leaves the verdict unknown" 2 \
  "UNKNOWN reason=report-timing-unknown newest=2026-11-09/120000"

# ── long runs (devantler-tech/platform#7977) ──────────────────────────────────
scenario live-long-run
index report.md report-161500.md transcript-161500.jsonl >"$FAKE/runs_2026-11-09_"
timed_report "$FAKE/runs_2026-11-09_report.md" 2026-11-09T09:00:00Z 2026-11-09T12:01:00Z
timed_report "$FAKE/runs_2026-11-09_report-161500.md" 2026-11-09T16:15:00Z 2026-11-09T16:45:00Z
live
expect "a run of the newest date past half the deadline is named, and the lane still produces" 0 \
  "KAGENT-LANE=PRODUCING newest=2026-11-09/161500 age_days=1 transcript=present long_run=2026-11-09 long_run_minutes=181"
timed_report "$FAKE/runs_2026-11-09_report.md" 2026-11-09T09:00:00Z 2026-11-09T11:00:00Z
live
expect "a run of exactly two hours is not a long run" 0 "KAGENT-LANE=PRODUCING newest=2026-11-09/161500"
absent "a run of exactly two hours is not named" "long_run="
timed_report "$FAKE/runs_2026-11-09_report.md" 2026-11-09T09:00:00Z 2026-11-09T11:00:01Z
live
expect "a run one second past two hours is named" 0 "long_run=2026-11-09 long_run_minutes=120"
printf '# kagent run\n\n- Started: 2026-11-09T09:00:00Z\n' >"$FAKE/runs_2026-11-09_report.md"
live
absent "a report without an Ended line is skipped, not read as a long run" "long_run="
printf 'error: the server has asked for the client to provide credentials\n' >"$FAKE/runs_2026-11-09_report.md.err"
live
expect "an unreadable report of the newest date is reported, and the lane still produces" 0 \
  "KAGENT-LANE=PRODUCING newest=2026-11-09/161500 age_days=1 transcript=present long_run=unknown"
rm "$FAKE/runs_2026-11-09_report.md.err"
cadence_md '18 runs/day' '4 runs/day' >"$FAKE/AGENTS.md"
role_store "$FAKE/improver"
timed_report "$FAKE/improver/runs_2026-11-09_report-161500.md" 2026-11-09T16:15:00Z 2026-11-09T19:30:00Z
live
expect "an improver run past half the deadline is named with the improver's fields" 0 \
  "improver=PRODUCING improver_newest=2026-11-09/161500 improver_age_days=1 improver_transcript=present improver_long_run=2026-11-09/161500 improver_long_run_minutes=195"

scenario live-no-transcript
index report.md >"$FAKE/runs_2026-11-09_"
live
expect "a run without its transcript is producing and says the transcript is missing" 0 \
  "KAGENT-LANE=PRODUCING newest=2026-11-09 age_days=1 transcript=missing"

scenario live-suspended
cadence_md '1 run/day; suspended' >"$FAKE/AGENTS.md"
live
expect "a suspended lane is NOT-SCHEDULED, not producing and not down" 2 "KAGENT-LANE=NOT-SCHEDULED"
asserts=$((asserts + 1))
if [ -z "$(requests)" ]; then
  pass "a suspended lane's liveness does not read the store"
else note_fail "a suspended lane's liveness read the store: $(requests)"; fi

scenario live-no-row
printf '### Cadence & focus\n' >"$FAKE/AGENTS.md"
live
expect "a missing cadence row is UNKNOWN" 2 "KAGENT-LANE=UNKNOWN reason=cadence-row-missing-or-unreadable"

scenario live-unreachable
printf 'Unable to connect to the server: dial tcp 192.0.2.10:6443: i/o timeout\n' >"$FAKE/_root.err"
live
expect "an unreachable store is UNKNOWN, never NOT-PRODUCING" 2 "KAGENT-LANE=UNKNOWN reason=store-unreachable"
absent "an unreachable store's verdict never prints kubectl's address" "192.0.2.10"

scenario live-unparseable
printf '<html><body>sign in</body></html>\n' >"$FAKE/_root"
live
expect "an unparseable store index is UNKNOWN" 2 "KAGENT-LANE=UNKNOWN reason=store-index-unparseable"

scenario live-no-run-yet
index memory/ >"$FAKE/_root"
live
expect "a store with no run yet is UNKNOWN, neither producing nor down" 2 "KAGENT-LANE=UNKNOWN reason=no-run-yet"

scenario live-run-folder-refused
printf 'Error from server (Forbidden): forbidden\n' >"$FAKE/runs_2026-11-09_.err"
live
expect "an unreadable run folder is UNKNOWN" 2 "KAGENT-LANE=UNKNOWN reason=run-folder-refused newest=2026-11-09"

scenario live-run-folder-unparseable
printf 'not an index\n' >"$FAKE/runs_2026-11-09_"
live
expect "an unparseable run folder index is UNKNOWN" 2 "KAGENT-LANE=UNKNOWN reason=run-folder-index-unparseable"

scenario live-report-refused
printf 'Error from server (ServiceUnavailable): no endpoints available\n' >"$FAKE/runs_2026-11-09_report.md.err"
live --max-age-days 1
expect "a listed report that cannot be read is UNKNOWN, not NOT-PRODUCING" 2 "KAGENT-LANE=UNKNOWN reason=report-unavailable newest=2026-11-09"
live
expect "an unreadable newer report leaves the older completion as evidence" 0 \
  "latest_outcome=unknown last_completed=2026-11-08"

# ── a failed context resolution stays failed (#4909) ──────────────────────────
# Every mode stops at its first failed read, so no mode reads twice after one. This lifts the
# reader's own classify, resolve_context and store_get out of the script and reads twice. kubectl
# given an empty --context uses the kubeconfig's current context, which can be the admin one, so
# the second read must fail the same way and must never reach kubectl.
lift_reads() { # <output script> — the lifted functions and a loop that reads the root twice
  {
    printf '%s\n' 'set -Eeuo pipefail' "trap 'exit 2' ERR"
    printf 'KUBECTL=%q\nscript_dir=%q\ntmp=%q\n' "$tmp/kubectl" "$root/.claude/scripts" "$FAKE"
    printf '%s\n' 'PROXY="/api/v1/namespaces/agentic-engineer/services/agentic-engineer-lane-store-reader/proxy"' \
      'context=""' 'contexted=0' 'read_class=""'
    for fn in classify resolve_context store_get; do
      awk -v fn="$fn" '$0 == fn "() {" { on = 1 } on { print } on && $0 == "}" { exit }' "$reader"
    done
    printf '%s\n' 'for attempt in 1 2; do' \
      '  if store_get "" "$tmp/read.$attempt" 30s; then echo "read $attempt ok"; else echo "read $attempt failed: $read_class"; fi' \
      'done'
  } >"$1"
}
scenario resolve-twice
lift_reads "$FAKE/lifted.sh"
asserts=$((asserts + 1))
lifted=$(grep -cE '^(classify|resolve_context|store_get)\(\) \{$' "$FAKE/lifted.sh" || true)
if [ "$lifted" = 3 ]; then
  pass "the three read functions are lifted from the reader"
else note_fail "lifted $lifted of the 3 read functions; the cases below prove nothing"; fi
touch "$FAKE/config.fail"
set +e
out=$(bash "$FAKE/lifted.sh" 2>"$tmp/err")
rc=$?
set -e
err=$(cat "$tmp/err")
expect "a failed context resolution fails the first read" 0 "read 1 failed: no-prod-context"
expect "a read after a failed context resolution is still refused, as no prod context" 0 "read 2 failed: no-prod-context"
asserts=$((asserts + 1))
if [ ! -e "$FAKE/contexts" ]; then
  pass "no read after a failed context resolution reaches kubectl"
else note_fail "kubectl was called after a failed context resolution: $(cat "$FAKE/contexts")"; fi
rm -f "$FAKE/config.fail" "$FAKE/config.calls" "$FAKE/contexts"
set +e
out=$(bash "$FAKE/lifted.sh" 2>"$tmp/err")
rc=$?
set -e
err=$(cat "$tmp/err")
expect "a resolved context serves the first read" 0 "read 1 ok"
expect "a resolved context serves a later read" 0 "read 2 ok"
asserts=$((asserts + 1))
if [ "$(cat "$FAKE/config.calls")" = config ] && [ "$(sort -u "$FAKE/contexts")" = "context=[prod-ctx]" ]; then
  pass "the context is resolved once and every read uses the scoped one"
else note_fail "kubeconfig reads: $(wc -l <"$FAKE/config.calls"); contexts: $(sort -u "$FAKE/contexts" | tr '\n' ' ')"; fi

scenario live-no-clock
mkdir -p "$FAKE/bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$FAKE/bin/date"
chmod +x "$FAKE/bin/date"
set +e
PATH="$FAKE/bin:$PATH" KUBECTL="$tmp/kubectl" bash "$reader" liveness --agents-md "$FAKE/AGENTS.md" >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
out=$(cat "$tmp/out")
err=$(cat "$tmp/err")
expect "a clock that cannot be read is UNKNOWN, never a verdict" 2 "KAGENT-LANE=UNKNOWN reason=no-usable-clock"

if [ "$fails" -ne 0 ]; then
  echo "kagent-lane-runs.test.sh: $fails of $asserts assertions FAILED" >&2
  exit 1
fi
echo "kagent-lane-runs.test.sh: all $asserts assertions passed"
completed=1
