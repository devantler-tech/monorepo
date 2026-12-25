---
name: maintain-provider-kagent
description: Maintenance + advance task menu for devantler-tech/provider-kagent — a native Go Crossplane provider for kagent that manages the schedules of its agents as `Schedule` resources over kagent's own API. A shared library the platform cluster will consume so the schedules of the Agentic Engineer and Agent Improver are declared in Git. Use when the daily maintainer selects provider-kagent.
---

# Maintain: kagent Crossplane provider (shared infra library)

- **Serves:** people who already run Crossplane and want the schedules of their kagent agents in Git; in this portfolio, the platform cluster, which will install the provider ([README](https://github.com/devantler-tech/provider-kagent#readme)) · **Outcome:** schedules managed as Kubernetes resources, adopted with their ID and past runs instead of recreated
- **Constraints:** a native provider that calls kagent's API with a copy of kagent's own generated client, so each kagent release is compared with that copy; a schedule is found by its name and Agent, never by a stored ID; two matches or an unfinished list change nothing; generated files change only through `make generate`
- **Non-goals:** Agents, models and other objects that kagent already has Kubernetes resources for
- **Evidence:** UNKNOWN

A native [Crossplane](https://crossplane.io) provider for [kagent](https://kagent.dev), written in Go
because kagent keeps schedules in its database and has no Kubernetes resource for them. A **shared
library** in the portfolio: the `platform` cluster will consume it and move the agents' schedules to
`Schedule` resources (platform#8470). Until that lands, a Job still sets them.

The canonical task menu lives **in the repo itself**: read the **`## Maintenance`** section of
`libraries/provider-kagent/AGENTS.md` (on the submodule's latest `main`):
<https://github.com/devantler-tech/provider-kagent/blob/main/AGENTS.md>. This card is a pointer
by design; the menu is maintained once, in the product's own `AGENTS.md`.

The standout recurring task is **tracking kagent**: when it ships a release, compare its schedule API
with the copied client. If kagent ever ships a schedule resource of its own, move to it and archive
the provider.

Shared cross-repo rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md).

## Roadmap & enhancement

Roadmap lives in **GitHub Issues** on `devantler-tech/provider-kagent` (native `Epic` issue
types, sub-issues and milestones). To **advance** (resource coverage, test coverage, CI/CD health,
docs) follow [`product-engineering`](../../product-engineering/SKILL.md).
