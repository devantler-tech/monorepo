# ADR 0025 — Maintainer asks are private

- **Status:** Accepted by direct maintainer direction
- **Date:** 2026-12-31
- **Amends:** [ADR 0024](0024-asks-and-announcements-without-a-digest.md), where the asks stand

## Context

Asks, shares and announcements for the maintainer were issues in this public repository. They could hold
only sanitized context, so many pointed to a second, private text, and he spent time on finding out what
an ask was about. On 31 December 2026 he asked for all of them to move to the private handbook, now and
from then on, with enough detail that he can act at once.

## Decision

- **Every ask, share and announcement is an issue in `devantler-tech/handbook`.** The label, the kinds and
  the emoji in the title stay the same.
- **An ask explains itself.** It opens with `### What this is about`, and holds the texts, amounts, names
  and exact steps he needs. The other four sections stay.
- **Secret values stay out.** The check looks for credentials only, no longer for amounts, names or hosts.
- **The check finds strays.** `.claude/scripts/maintainer-asks.sh check` reports an open ask in this
  repository, and a handbook that isn't private.
- **Urgent delivery moves along.** The workflow stands in the handbook and runs the reviewed helper from
  this repository's `main`.

## Consequences

- Work in a public repository can still wait for an ask. The native link shows its content only to those who
  can read the handbook.
- An agent that can't write to the handbook can't ask. It says so in its run report and never files a
  public ask instead.
- Closed asks move too (maintainer, 2026-12-31), by GitHub's own transfer. It keeps every reply with its author,
  and a link to the old address opens the new one for those who can read the handbook.
- The handbook's issues never go on the public project board, so asks no longer do either.
