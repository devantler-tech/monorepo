---
name: maintain-provider-healthchecks
description: Maintenance + advance task menu for devantler-tech/provider-healthchecks — a native Go Crossplane provider for Healthchecks.io (checks) over the Healthchecks Management API v3, hosted or self-hosted. A shared library consumed by the platform cluster to manage its uptime and cron checks as Kubernetes resources. Use when the daily maintainer selects provider-healthchecks.
---

# Maintain: Healthchecks Crossplane provider (shared infra library)

- **Serves:** people who already run Crossplane and want their Healthchecks.io checks configured from Git; in this portfolio, the platform cluster ([README](https://github.com/devantler-tech/provider-healthchecks#readme)) · **Outcome:** Healthchecks checks managed as Kubernetes resources, with each check's ping URL published to a connection secret
- **Constraints:** a native provider that talks to the Healthchecks Management API v3 directly, so each Healthchecks release is checked against the endpoints it calls; the API can list integrations but not create them; generated files change only through `make generate`
- **Non-goals:** UNKNOWN
- **Evidence:** UNKNOWN

A native [Crossplane](https://crossplane.io) provider for [Healthchecks.io](https://healthchecks.io),
written in Go against the Healthchecks Management API v3 rather than generated from a Terraform
provider. A **shared library** in the portfolio: the `platform` cluster consumes it (a `Provider` CR +
`ProviderConfig`) to manage its uptime check declaratively (monorepo#5328, platform#7310).

The canonical task menu lives **in the repo itself**: read the **`## Maintenance`** section of
`libraries/provider-healthchecks/AGENTS.md` (on the submodule's latest `main`):
<https://github.com/devantler-tech/provider-healthchecks/blob/main/AGENTS.md>. This card is a pointer
by design; the menu is maintained once, in the product's own `AGENTS.md`.

The standout recurring task is **tracking Healthchecks releases**: diff `hc/api/views.py`,
`Check.to_dict`, `hc/api/decorators.py` and the time-zone table in `hc/lib/tz.py` against the last
verified state, then update the client and its test fake together. A `v4` API is a new API version, not
a bump.

Shared cross-repo rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md).

## Roadmap & enhancement
Roadmap lives in **GitHub Issues** on `devantler-tech/provider-healthchecks` (native `Epic` issue
types, sub-issues and milestones). To **advance** (resource coverage, test coverage, CI/CD health,
docs) follow [`product-engineering`](../../product-engineering/SKILL.md).
