---
name: maintain-provider-cloudflare
description: Maintenance + advance task menu for devantler-tech/provider-cloudflare — a native Go Crossplane provider for Cloudflare (zones, zone settings, bot management, DNS records, R2 buckets with their locks, lifecycle rules and managed domain, and account API tokens) over the official cloudflare-go SDK. A shared library consumed by the platform cluster so the cloudflare tenant can declare the account's objects as Kubernetes resources. Use when the daily maintainer selects provider-cloudflare.
---

# Maintain: Cloudflare Crossplane provider (shared infra library)

- **Serves:** people who already run Crossplane and want their Cloudflare zone, DNS records, R2 buckets and account API tokens configured from Git; in this portfolio, the platform cluster and the `cloudflare` tenant ([README](https://github.com/devantler-tech/provider-cloudflare#readme)) · **Outcome:** Cloudflare account objects managed as Kubernetes resources, adopted instead of recreated
- **Constraints:** a native provider that calls the Cloudflare API through the official `cloudflare-go` SDK,
  so each SDK release is checked against the services it uses; objects are adopted by name; a `DNSRecord`
  is adopted by name and type only when it is the one record of that name and type, or when exactly one
  of several has the spec's content and that reconcile saves its ID as the external name, and otherwise
  needs the record ID in its `crossplane.io/external-name` annotation; a token's scopes and IP conditions
  come from a Secret; generated files change only through `make generate`
- **Non-goals:** UNKNOWN
- **Evidence:** UNKNOWN

A native [Crossplane](https://crossplane.io) provider for [Cloudflare](https://www.cloudflare.com),
written in Go rather than generated from a Terraform provider (upstream's native provider is archived
and the upjet one has no release). A **shared library** in the portfolio: the `platform` cluster
consumes it (a `Provider` CR + `ClusterProviderConfig`), and the `cloudflare` tenant declares the
account's objects with it (monorepo#5328, devantler-tech/cloudflare#128).

The canonical task menu lives **in the repo itself**: read the **`## Maintenance`** section of
`libraries/provider-cloudflare/AGENTS.md` (on the submodule's latest `main`):
<https://github.com/devantler-tech/provider-cloudflare/blob/main/AGENTS.md>. This card is a pointer
by design; the menu is maintained once, in the product's own `AGENTS.md`.

The standout recurring task is **tracking the SDK and the API**: when `cloudflare-go` ships a release,
check the services and enums the provider uses, confirm or retire the API behaviour its `AGENTS.md`
lists as assumed, and update the client and its test fake (`cloudflaretest`) together.

Shared cross-repo rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md).

## Roadmap & enhancement
Roadmap lives in **GitHub Issues** on `devantler-tech/provider-cloudflare` (native `Epic` issue
types, sub-issues and milestones). To **advance** (resource coverage, test coverage, CI/CD health,
docs) follow [`product-engineering`](../../product-engineering/SKILL.md).
