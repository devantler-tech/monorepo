---
name: maintain-applications
description: Maintenance task menu for the platform-tenant apps wedding-app, ascoachingogvaner and eksempelby-cykler (all SvelteKit + TS), whose content and guests stay private whatever the repositories' visibility. Conservative: triage, dependency/security hygiene, CI health, small confident fixes. Use when the daily maintainer selects applications.
---

# Maintain: Applications (platform tenants)

- **Serves:** wedding-app: invited guests, who RSVP, request a room and read the programme; ascoachingogvaner: visitors to a Danish coaching practice, who read about it and book a time; eksempelby-cykler: owners who consider a website from us, and click through a finished example · **Outcome:** each audience can find what it needs and act (each repository's README)
- **Constraints:** guest records, invitation codes and dietary notes never reach public issues or examples (wedding-app README); the coaching site is static, with no database, login or backend, and sends no mail itself; the example shop is made up, says so on every page, stays out of search engines, and never gets made-up customers, quotes or contact details (devantler-tech/business-site#2028)
- **Non-goals:** an invitation service for unrelated events (wedding-app README); new wedding or coaching sites in general (root `AGENTS.md` Stack map)
- **Evidence:** UNKNOWN

Each app's canonical maintenance task menu lives **in its own repo** — read the
**`## Maintenance`** section of each `AGENTS.md` (on the submodule's latest `main`):
- `applications/wedding-app/AGENTS.md` — <https://github.com/devantler-tech/wedding-app/blob/main/AGENTS.md>
- `applications/ascoachingogvaner/AGENTS.md` — <https://github.com/devantler-tech/ascoachingogvaner/blob/main/AGENTS.md>
- `eksempelby-cykler`, which is not a submodule: clone it — <https://github.com/devantler-tech/eksempelby-cykler/blob/main/AGENTS.md>

The first two are submodules and usually not checked out — populate at the pinned commit with the fail-closed
wrapper `.claude/scripts/submodule-init.sh applications/<name>` (**never** a bare
`git submodule update --init`, which re-introduces the shared `core.worktree` and collapses every
parallel session into one tree; never `--remote`), or do GitHub-API-only work.
All three repositories are public today (read `.private` live, never from this card), but the guest
and client details they handle are not — extra discretion. Shared cross-repo rules are in the monorepo
[`AGENTS.md`](../../../../AGENTS.md). This card is a pointer by design.

## Roadmap & enhancement
Each app's roadmap lives in **GitHub Issues** on its repo (`roadmap` label). Read `work/product-planning.md` in the private handbook via the [advance guide](../../../guides/advance-work.md).
Work **conservatively** (private
data, extra discretion). Stay within the app owner's intent; don't add features
without direction.
