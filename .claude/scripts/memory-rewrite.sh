#!/usr/bin/env bash
#
# memory-rewrite.sh — fail-closed whole-file rewrite for the shared durable
# memory store (monorepo#2293).
#
# The footgun this closes: agents "surgically" trim a section with
#   s=$(grep -n '^## …' "$f" | cut -d: -f1)
#   { sed -n "1,$((s-1))p" "$f"; echo replacement; } > /tmp/new && mv /tmp/new "$f"
# When grep matches nothing (a sibling restructured the file), s is empty,
# sed gets `1,-1p`, errors and emits nothing, the `{…}` block still produces
# a near-empty stream, and `mv` permanently clobbers an unversioned file.
# Measured 2026-07-20: two independent ticks destroyed learnings.md and
# portfolio-status.md the same day; neither was recoverable.
#
# This helper backs up first, refuses empty/non-positive keep-through bounds,
# refuses empty or drastically-shrunk rebuilds (unless --allow-shrink), refuses
# a rebuild that drops a markdown heading the original had, and only then
# swaps. Prefer a non-clobbering append when you can; use this only when a
# whole-file rewrite is genuinely required.
#
# Usage:
#   memory-rewrite.sh --file <path> --from <new-content-path> [options]
#   memory-rewrite.sh --file <path> --stdin [options]
#   memory-rewrite.sh --file <path> --keep-through <N> --suffix <path> [options]
#
# Options:
#   --allow-shrink          permit a rebuild smaller than --max-shrink-pct of the original
#   --max-shrink-pct N      refuse when new size < (100-N)% of old (default: 50)
#   --backup-dir <dir>      directory for the pre-swap backup (default: same dir as --file)
#   --expected-sha256 <hex> bind a prepared candidate to its original source snapshot
#
# Exit codes:
#   0  rewrite read back; stdout carries backup and displaced-inode paths
#   1  content refused (empty, shrink, lost heading) — target untouched
#   2  usage, unsupported exchange, or incomplete operation — inspect receipts
set -Eeuo pipefail

DEFAULT_MAX_SHRINK_PCT=50

file=""
from=""
stdin=0
keep_through=""
suffix=""
allow_shrink=0
max_shrink_pct="$DEFAULT_MAX_SHRINK_PCT"
backup_dir=""
expected_digest=""

usage() {
  sed -n '/^# Usage:/,/^#   2 /p' "$0" | sed 's/^# \{0,1\}//'
}

fail_usage() {
  echo "memory-rewrite: $*" >&2
  usage >&2
  exit 2
}

fail_content() {
  echo "memory-rewrite: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --file)
    file="${2-}"
    shift 2 || fail_usage "--file needs a path"
    ;;
  --from)
    from="${2-}"
    shift 2 || fail_usage "--from needs a path"
    ;;
  --stdin)
    stdin=1
    shift
    ;;
  --keep-through)
    keep_through="${2-}"
    shift 2 || fail_usage "--keep-through needs a line number"
    ;;
  --suffix)
    suffix="${2-}"
    shift 2 || fail_usage "--suffix needs a path"
    ;;
  --allow-shrink)
    allow_shrink=1
    shift
    ;;
  --max-shrink-pct)
    max_shrink_pct="${2-}"
    shift 2 || fail_usage "--max-shrink-pct needs an integer"
    ;;
  --backup-dir)
    backup_dir="${2-}"
    shift 2 || fail_usage "--backup-dir needs a path"
    ;;
  --expected-sha256)
    [[ -z "$expected_digest" ]] || fail_usage "--expected-sha256 must not be repeated"
    expected_digest="${2-}"
    [[ "$expected_digest" =~ ^[a-f0-9]{64}$ ]] || fail_usage "--expected-sha256 needs 64 lowercase hex characters"
    shift 2
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *) fail_usage "unknown argument '$1'" ;;
  esac
done

[[ -n "$file" ]] || fail_usage "--file is required"
[[ -f "$file" ]] || fail_usage "target file not found: $file"

# Snapshot the target's content BEFORE anything reads or derives from it. The
# store is multi-writer, so a sibling can rewrite $file while this run is
# assembling and validating its candidate — and replacing it afterwards would
# silently discard that newer content, which is the loss this helper exists to
# prevent. Re-checked immediately before the swap.
original_digest="$(shasum -a 256 -- "$file" | awk '{print $1}')"
if [[ -n "$expected_digest" && "$expected_digest" != "$original_digest" ]]; then
  fail_content "refused stale candidate: source no longer matches its expected snapshot; target untouched"
fi

# Exactly one content source.
source_count=0
[[ -n "$from" ]] && source_count=$((source_count + 1))
[[ "$stdin" -eq 1 ]] && source_count=$((source_count + 1))
[[ -n "$keep_through" || -n "$suffix" ]] && source_count=$((source_count + 1))
[[ "$source_count" -eq 1 ]] || fail_usage "provide exactly one of --from, --stdin, or --keep-through/--suffix"

if ! [[ "$max_shrink_pct" =~ ^[0-9]+$ ]]; then
  fail_usage "--max-shrink-pct must be a non-negative integer (got '$max_shrink_pct')"
fi
printf -v max_shrink_pct '%d' "$((10#$max_shrink_pct))"
if [[ "$max_shrink_pct" -lt 0 || "$max_shrink_pct" -gt 99 ]]; then
  fail_usage "--max-shrink-pct must be 0..99 (got '$max_shrink_pct')"
fi

workdir="$(mktemp -d "${TMPDIR:-/tmp}/memory-rewrite.XXXXXX")"
# Bash 3.2 reports a `set -u` abort to an EXIT trap as status 0, and the trap's own successful
# cleanup then becomes the script's status. Completion is recorded explicitly, so reaching the end is
# the only way a zero status leaves this script; an abort reports UNKNOWN (monorepo#3414).
memory_rewrite_finished=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
memory_rewrite_cleanup() {
  local rc=$?
  rm -rf "$workdir"
  if [ "$memory_rewrite_finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "memory-rewrite: aborted before finishing; reporting UNKNOWN rather than a clean pass" >&2
    rc=2
  fi
  exit "$rc"
}
trap memory_rewrite_cleanup EXIT

new_path="$workdir/new"

if [[ -n "$from" ]]; then
  [[ -f "$from" ]] || fail_usage "--from file not found: $from"
  cp "$from" "$new_path"
elif [[ "$stdin" -eq 1 ]]; then
  cat >"$new_path"
else
  # Assemble: lines 1..N of the target + suffix. Bound must be a positive integer —
  # this is the empty-grep failure mode made explicit.
  if [[ -z "$keep_through" ]]; then
    fail_usage "--keep-through is empty or missing (refusing the sed 1,-1p footgun)"
  fi
  # Reject a leading minus before base-10 normalisation — bash `$((10#-3))` is a
  # syntax error and would exit 1 under `set -e` instead of the usage exit 2.
  if [[ "$keep_through" == -* ]]; then
    fail_usage "--keep-through must be >= 1 (got '$keep_through'); refusing empty/non-positive bound"
  fi
  if ! [[ "$keep_through" =~ ^[0-9]+$ ]]; then
    fail_usage "--keep-through must be an integer (got '$keep_through')"
  fi
  # Normalise leading zeros via 10#; reject non-positive.
  printf -v keep_through '%d' "$((10#$keep_through))"
  if [[ "$keep_through" -lt 1 ]]; then
    fail_usage "--keep-through must be >= 1 (got '$keep_through'); refusing empty/non-positive bound"
  fi
  [[ -n "$suffix" ]] || fail_usage "--keep-through requires --suffix"
  [[ -f "$suffix" ]] || fail_usage "--suffix file not found: $suffix"
  target_lines="$(wc -l <"$file" | tr -d '[:space:]')"
  if [[ "$keep_through" -gt "$target_lines" ]]; then
    fail_usage "--keep-through $keep_through exceeds file line count $target_lines"
  fi
  {
    sed -n "1,${keep_through}p" "$file"
    cat "$suffix"
  } >"$new_path"
fi

old_bytes="$(wc -c <"$file" | tr -d '[:space:]')"
new_bytes="$(wc -c <"$new_path" | tr -d '[:space:]')"

if [[ "$new_bytes" -eq 0 ]]; then
  fail_content "refused empty rebuild of $file (new content is 0 bytes); target untouched"
fi

if [[ "$allow_shrink" -eq 0 ]]; then
  # Keep at least (100 - max_shrink_pct)% of the original size.
  min_bytes=$((old_bytes * (100 - max_shrink_pct) / 100))
  # Always require at least 1 byte when old was non-empty (covered above).
  if [[ "$old_bytes" -gt 0 && "$new_bytes" -lt "$min_bytes" ]]; then
    fail_content "refused drastic shrink of $file: new=${new_bytes}B old=${old_bytes}B (below $((100 - max_shrink_pct))% keep); re-run with --allow-shrink if intentional"
  fi
fi

# Structure guard: if the original had a markdown heading, the rebuild must too.
if grep -qE '^#{1,6}[[:space:]]' "$file"; then
  if ! grep -qE '^#{1,6}[[:space:]]' "$new_path"; then
    fail_content "refused rebuild of $file: original had a markdown heading and the new content does not; target untouched"
  fi
fi

# Frontmatter guard: if the original opened with YAML frontmatter, keep it — and
# keep it CLOSED. An opening `---` with no closing delimiter is not frontmatter:
# a markdown consumer reads the rest of the document as an unterminated block, so
# a line-1-only check accepts a rebuild that has silently swallowed the body into
# metadata. Both delimiters are required before the candidate is accepted.
#
# The closing scan uses awk rather than `tail -n +2 … | grep -q`: under the
# `pipefail` set above, grep exits on the first match and the writer ahead of it
# takes SIGPIPE, so the pipeline intermittently reports 141 on a file that IS
# well-formed. awk reads the file directly and has no such race.
#
# A CRLF store ends each delimiter with a carriage return. memory-archive.sh reads
# `---\r` as a delimiter and routes its rewrite through here, so both checks strip
# one trailing `\r` too; otherwise a CRLF store's frontmatter could be dropped.
old_first_line="$(head -n 1 "$file")"
new_first_line="$(head -n 1 "$new_path")"
if [[ "${old_first_line%$'\r'}" == '---' ]]; then
  if [[ "${new_first_line%$'\r'}" != '---' ]]; then
    fail_content "refused rebuild of $file: original had YAML frontmatter and the new content does not; target untouched"
  fi
  if ! awk '{ sub(/\r$/, "") } NR > 1 && $0 == "---" { found = 1 } END { exit !found }' "$new_path"; then
    fail_content "refused rebuild of $file: new content opens YAML frontmatter but never closes it; target untouched"
  fi
fi

# Staleness gate: refuse if the target moved under us since the snapshot above.
# Checked here — after every validation, before any artifact is written — so a
# refusal leaves neither a backup nor a swap file behind.
current_digest="$(shasum -a 256 -- "$file" | awk '{print $1}')"
if [[ "$current_digest" != "$original_digest" ]]; then
  fail_content "refused stale rewrite of $file: another writer changed it while this rebuild was being assembled; target untouched — re-read it and rebuild"
fi

# Compile before persistent artifacts. The final native exchange retains the
# actually displaced inode, closing the last digest-to-rename data-loss window.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=go-helper-build.sh
. "$script_dir/go-helper-build.sh" || exit 2
if ! go_helper_build "$script_dir/memory-backup-go" "$workdir/memory-replace" ./cmd/memory-replace; then
  echo 'memory-rewrite: replacement backend unavailable; target untouched' >&2
  exit 2
fi

# Keep the independent ordinary backup even when a later exchange is uncertain.
if [[ -z "$backup_dir" ]]; then
  backup_dir="$(dirname "$file")"
fi
mkdir -p "$backup_dir"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
base="$(basename "$file")"
backup_path="$backup_dir/${base}.bak.${stamp}.$$"
cp "$file" "$backup_path"

swap="$file.memory-rewrite.$$"
cp "$new_path" "$swap"
# The copy and backup above take time too. Preserve an intervening writer and
# keep both recoverable copies rather than replacing newer bytes (#2990).
current_digest="$(shasum -a 256 -- "$file" | awk '{print $1}')"
if [[ "$current_digest" != "$original_digest" ]]; then
  fail_content "refused stale rewrite of $file during swap preparation; backup=$backup_path prepared=$swap; target untouched"
fi
if ! "$workdir/memory-replace" "$file" "$swap" "$original_digest"; then
  echo "memory-rewrite: incomplete; backup=$backup_path prepared=$swap; inspect recovery receipts before any retry" >&2
  exit 2
fi
rm -f -- "$swap"

printf 'memory-rewrite: ok file=%s backup=%s new_bytes=%s\n' "$file" "$backup_path" "$new_bytes"
memory_rewrite_finished=1
exit 0
