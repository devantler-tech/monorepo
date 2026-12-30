---
name: maintain-ksail
description: Maintenance task menu for devantler-tech/ksail (a Go CLI for local Kubernetes GitOps). Triage, bug fixes, CI/workflow health + CI-failure & flaky-test investigation, docs, driving actionable trusted-author PRs to merge including dependency-bot PRs that cannot finish autonomously, weekly E2E coverage + live reliability testing, and the monthly KSail Strategy roadmap. Use when the daily maintainer selects KSail.
---

# Maintain: KSail

- **Serves:** people who set up, deploy to and operate Kubernetes clusters, from a terminal, VS Code or an AI assistant · **Outcome:** cluster setup, application deployment and everyday operations in one tool ([README](https://github.com/devantler-tech/ksail#readme))
- **Constraints:** local clusters need only Docker; cloud providers need their own setup and incur charges (README)
- **Non-goals:** UNKNOWN
- **Evidence:** UNKNOWN

The canonical KSail maintenance task menu lives **in the repo itself** — read the **`## Maintenance`**
section of `applications/ksail/AGENTS.md` (on the submodule's latest `main`):
<https://github.com/devantler-tech/ksail/blob/main/AGENTS.md>.

Shared cross-repo rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md). This card is a
pointer by design — the menu is maintained once, in the product's own `AGENTS.md`, so it stays
correct for every compatible agent harness.

This card also covers `devantler-tech/ksail-cluster-action`, the GitHub Action that calls the cluster action in KSail.
It has no folder here; read its own `AGENTS.md`.

## Roadmap & enhancement
KSail's roadmap lives in **GitHub Issues** on `devantler-tech/ksail` (`roadmap`-labelled epics +
milestones) — the portfolio's most active tracker. To **advance** it (strategy review, decompose &
triage, implement, coverage, performance, refactor) follow
[`product-engineering`](../../product-engineering/SKILL.md). KSail's heavy cadences — weekly E2E + live
reliability and the **Monthly KSail Strategy** (month start) — are defined in the
`## Maintenance` section of its `AGENTS.md`.

## Real-cluster trials

A provider fix whose user evaluation needs a real cluster (EKS, Hetzner) is tried within the
portfolio's one autonomous real-cluster trial a day. When several finished pull requests for the same
provider are waiting, evaluate them together in one trial of an **integration revision** that merges
them, as the [cadence guide](../../../guides/cadence.md#cadence--focus--how-the-schedule-behaves)
describes: one cluster, one deadline, verified cleanup, an evaluation comment on each included pull
request naming the revision and its own head, and the integration branch deleted afterwards.
