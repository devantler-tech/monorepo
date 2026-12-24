---
name: maintain-bookkeeper
description: Product card for devantler-tech/bookkeeper, the small Go program that sends the suite's supplier invoices from a mailbox to Numina and drafts the entries for its Stripe payments. Use when the Agentic Engineer selects bookkeeper.
---

# Maintain: Bookkeeper

- **Serves:** the business's bookkeeping · **Outcome:** supplier invoices and Stripe payments reach the Numina books without anyone entering them by hand ([README](https://github.com/devantler-tech/bookkeeper#readme))
- **Constraints:** fixed rules only, no AI; the standard library only; it may read mail and set one of two keywords, upload to Numina's inbox, read Stripe and write draft journal entries, and nothing more
- **Non-goals:** booking, which stays in Numina; guessing the VAT of a sale, which comes from its Stripe invoice
- **Responsibility:** this integration makes sure every business payment ends up correctly registered in Numina. It delivers what Numina needs, and the booking itself stays in Numina. Agents report its faults and gaps ([spend guide](../../../guides/spend-and-inference.md#business-purchases-reach-the-books))
- **Evidence:** UNKNOWN

`devantler-tech/bookkeeper` is one Go program with two commands, packaged with a Helm chart that runs
each as a daily CronJob: `collect-vouchers`, and `sync-stripe`, which is off by default. What is left
before `sync-stripe` runs for real is on devantler-tech/bookkeeper#25. It was created from the Go
template on 2026-11-13.

**After a release, check that the `Publish image and chart` run succeeded.** The GitHub release appears
even when it fails, and then nobody can install that version.

## Working on it

It is the `applications/bookkeeper` submodule (since 2026-11-15).

- **API-only work** (triage, review, comments) needs no checkout.
- **A code change** follows the usual product path: populate the submodule with
  `.claude/scripts/submodule-init.sh applications/bookkeeper`, acquire the issue claim, add the claimed work branch with
  `.claude/scripts/worktree-claim.sh add applications/bookkeeper ...`, and open an ordinary draft PR **in that
  repository**.

Its own `AGENTS.md` carries the validate commands and the task menu in `## Maintenance`; follow it.

## Privacy

The program handles the business's supplier mail. **No supplier names, amounts, mail subjects, file
names or credentials** may reach an issue, PR, log, test fixture or this card. Read visibility live
(`gh api repos/devantler-tech/bookkeeper --jq .private`) before publishing anything about it.

## Authority boundary

Never widen what the program may do to the mailbox or the books without the maintainer's decision:
that is a widened trust boundary, not ordinary feature work. Deploying it, and the credentials it
needs, belong to the platform (devantler-tech/platform#6160).
