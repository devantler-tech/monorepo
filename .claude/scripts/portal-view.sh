#!/usr/bin/env bash
# portal-view.sh — look at production portal pages as the read-only agent viewer.
#
# Agents kept opening https://portal.devantler.tech/ and stopping at the human sign-in, which
# needs the maintainer's passkey. They must never use a human login (monorepo#5486). This
# entrypoint launches the Go program in portal-view-go/ (monorepo#5487). It mints the viewer's
# short-lived token inside its own process, sends it only to the portal's origin, lets only GET
# and HEAD requests leave a fresh headless Chrome, and writes a screenshot and an accessibility
# snapshot per route to a private folder in the user cache, outside every checkout.
#
# USAGE
#   PORTAL_VIEW_CREDENTIAL_FILE=<private file> .claude/scripts/portal-view.sh /portal/operator ...
#   .claude/scripts/portal-view.sh --help-like-usage   (any bad flag prints the usage)
#
#   The credential file holds the viewer client's secret; the lane's secret store projects it.
#   Never read, print, copy or post the credential or a token. The portal redacts customer data
#   for this viewer, but screenshots still show internal work: never attach them to a public
#   issue, pull request or comment. Prove flows with Go tests in GitHub Actions or Testkube E2E
#   tests in Kubernetes, never by submitting forms in production.
#
# EXIT CODES
#   0  every route loaded on the portal with a 2xx status
#   1  a route returned another status or left the portal; each is printed
#   2  UNKNOWN: usage error, unreadable credential, refused token, browser failure, or the Go
#      program could not be built
set -euo pipefail
HERE="$(cd -- "$(dirname -- "$0")" && pwd -P)"
# /tmp, not TMPDIR, as go_helper_run does: TMPDIR can point at a volume that is not mounted.
BINARY="$(mktemp /tmp/portal-view.XXXXXX)" || exit 2
# Bash 3.2 reports a `set -u` abort to an EXIT trap as status 0, and the trap's own successful
# cleanup then becomes the script's status. Completion is recorded explicitly, so reaching a
# verdict is the only way a zero status leaves this script; an abort reports UNKNOWN (monorepo#3414).
portal_view_finished=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
portal_view_cleanup() {
  local rc=$?
  rm -f -- "$BINARY"
  if [ "$portal_view_finished" != 1 ] && [ "$rc" -eq 0 ]; then
    echo "portal-view: aborted before finishing; reporting UNKNOWN rather than a clean pass" >&2
    rc=2
  fi
  exit "$rc"
}
trap portal_view_cleanup EXIT
# shellcheck source=go-helper-build.sh
. "$HERE/go-helper-build.sh" || exit 2
if ! go_helper_build "$HERE/portal-view-go" "$BINARY" .; then
  echo "portal-view: could not build the Go helper -- UNKNOWN; nothing was loaded" >&2
  exit 2
fi
rc=0
"$BINARY" "$@" || rc=$?
portal_view_finished=1
exit "$rc"
