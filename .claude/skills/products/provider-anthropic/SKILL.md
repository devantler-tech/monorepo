---
name: maintain-provider-anthropic
description: Maintenance + advance task menu for devantler-tech/provider-anthropic — a native Go Crossplane provider for the Anthropic Admin API (workspaces, service accounts, workload identity federation issuers and rules). A shared library consumed by the platform cluster to manage its Anthropic Console objects as Kubernetes resources. Use when the daily maintainer selects provider-anthropic.
---

# Maintain: Anthropic Crossplane provider (shared infra library)

- **Serves:** people who already run Crossplane and want their Anthropic organization's workspaces, service accounts and federation configured from Git; in this portfolio, the platform cluster ([README](https://github.com/devantler-tech/provider-anthropic#readme)) · **Outcome:** Anthropic Console objects managed as Kubernetes resources, with each federation rule's IDs published to a connection secret
- **Constraints:** a native provider that talks to the Anthropic Admin API directly and signs in through workload identity federation, never an API key; objects are adopted by name, never by ID in Git; only the Console can change an issuer that an `org:admin` rule uses, so such an issuer is only ever observed
- **Non-goals:** UNKNOWN
- **Evidence:** UNKNOWN

A native [Crossplane](https://crossplane.io) provider for the [Anthropic](https://www.anthropic.com)
Admin API, written in Go rather than generated from a Terraform provider. A **shared library** in the
portfolio: the `platform` cluster consumes it (a `Provider` CR + `ClusterProviderConfig`) to manage the
Console objects behind the kagent lanes' Claude API access declaratively (monorepo#5328, platform#7417).

The canonical task menu lives **in the repo itself**: read the **`## Maintenance`** section of
`libraries/provider-anthropic/AGENTS.md` (on the submodule's latest `main`):
<https://github.com/devantler-tech/provider-anthropic/blob/main/AGENTS.md>. This card is a pointer
by design; the menu is maintained once, in the product's own `AGENTS.md`.

The standout recurring task is **tracking Admin API changes**: compare the endpoints and fields the
client calls with Anthropic's Admin API reference, then update the client and its test fake
(`anthropictest`) together, including the Console-only and archived-workspace error paths.

Shared cross-repo rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md).

## Roadmap & enhancement
Roadmap lives in **GitHub Issues** on `devantler-tech/provider-anthropic` (native `Epic` issue
types, sub-issues and milestones). To **advance** (resource coverage, test coverage, CI/CD health,
docs) follow [`product-engineering`](../../product-engineering/SKILL.md).
