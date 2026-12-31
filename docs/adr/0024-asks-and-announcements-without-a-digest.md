# ADR 0024 — Asks and announcements without a digest

- **Status:** Accepted by direct maintainer direction
- **Date:** 2026-12-31
- **Issue:** [#5935](https://github.com/devantler-tech/monorepo/issues/5935)
- **Supersedes:** [ADR 0009](0009-github-maintainer-asks-weekly-digest.md),
  [ADR 0010](0010-daily-maintainer-asks.md) and
  [ADR 0012](0012-digest-changelog-when-an-ask-is-filed.md)
- **Amends:** [ADR 0011](0011-github-maintainer-channel-cutover.md), its daily digest and changelog writer
- **Amended by:** [ADR 0025](0025-private-maintainer-asks.md), which moves the asks to the private handbook

## Context

A workflow repeated the open asks to the maintainer every day in a digest issue, with a changelog the
agents wrote for it. On 31 December 2026 he said that he does not read the digests, sees the asks and
announcements anyway, and prefers those.

## Decision

- **No digest.** The daily workflow, its sender, the changelog files and the duty to write them are
  removed. Git history keeps the old files.
- **The ask issue is the channel.** Asks, share asks and announcements stay `maintainer-ask` issues in
  this repository with four sections, and he answers on the issue. Each kind has its own emoji first in
  the title: 🙋 for an ask, 📤 for a share, 📣 for an announcement.
- **Urgent delivery stays.** An urgent ask still assigns him as `github-actions[bot]`, at most three
  times per UTC day.
- **Changes are tracked in a `CHANGELOG.md` where tracking is needed.** The release process of the
  repository that changed writes it, as [ADR 0002](0002-changelog-generation-mechanism.md) sets out for
  each repository family. Nobody writes one by hand, and no summary issue replaces the digest.

## Consequences

- `.claude/scripts/maintainer-asks.sh check` replaces the digest preview. It reads the whole ask,
  because all of it is public.
- An ask reaches him when he looks at his GitHub issues. Only an urgent ask sends a notification that
  does not depend on who filed it.
- The rules of ADR 0009 about public content and about which replies count as his still hold. They live in the
  [maintainer channels guide](../../.claude/guides/maintainer-channels.md).
