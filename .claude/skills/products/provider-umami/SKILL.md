---
name: maintain-provider-umami
description: Maintenance + advance task menu for devantler-tech/provider-umami — a native Go Crossplane provider for Umami analytics (teams, websites, users, team memberships) over the Umami 3.x HTTP API. A shared library consumed by the platform cluster to manage its Umami instance as Kubernetes resources. Use when the daily maintainer selects provider-umami.
---

# Maintain: Umami Crossplane provider (shared infra library)

- **Serves:** people who already run Crossplane and want their Umami instance configured from Git; in this portfolio, the platform cluster ([README](https://github.com/devantler-tech/provider-umami#readme)) · **Outcome:** Umami teams, websites, users and team memberships managed as Kubernetes resources
- **Constraints:** a native provider that talks to the Umami 3.x HTTP API directly, so each Umami release is checked against the routes it calls; generated files change only through `make generate`
- **Non-goals:** UNKNOWN
- **Evidence:** UNKNOWN

A native [Crossplane](https://crossplane.io) provider for [Umami](https://umami.is), written in Go
against the Umami 3.x HTTP API rather than generated from a Terraform provider. A **shared library** in
the portfolio: the `platform` cluster consumes it (a `Provider` CR + `ProviderConfig`) to manage its
Umami analytics instance declaratively (monorepo#5328).

The canonical task menu lives **in the repo itself**: read the **`## Maintenance`** section of
`libraries/provider-umami/AGENTS.md` (on the submodule's latest `main`):
<https://github.com/devantler-tech/provider-umami/blob/main/AGENTS.md>. This card is a pointer by
design; the menu is maintained once, in the product's own `AGENTS.md`.

The standout recurring task is **tracking Umami 3.x releases**: diff the API routes and schema the
client calls against the last verified tag, then update the client and its test fake together. A 4.x
release is a new API version, not a bump.

Shared cross-repo rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md).

## Roadmap & enhancement
Roadmap lives in **GitHub Issues** on `devantler-tech/provider-umami` (native `Epic` issue types,
sub-issues and milestones). To **advance** (resource coverage, test coverage, CI/CD health, docs)
follow [`product-engineering`](../../product-engineering/SKILL.md).
