---
name: maintain-provider-stalwart
description: Maintenance + advance task menu for devantler-tech/provider-stalwart — a native Go Crossplane provider for the Stalwart mail server that manages its singleton settings as `Setting` resources over Stalwart's own management API. A shared library the platform cluster will consume so the mail server's configuration is declared in Git. Use when the daily maintainer selects provider-stalwart.
---

# Maintain: Stalwart Crossplane provider (shared infra library)

- **Serves:** people who already run Crossplane and want their Stalwart mail server's settings configured from Git; in this portfolio, the platform cluster, which runs Stalwart itself and will install the provider ([README](https://github.com/devantler-tech/provider-stalwart#readme)) · **Outcome:** Stalwart settings managed as Kubernetes resources, adopted instead of recreated
- **Constraints:** a native provider that calls Stalwart's management API directly, so each Stalwart release is checked against the API behaviour its `AGENTS.md` lists as assumed;
  a `Setting` manages only the properties its spec names and never deletes anything on the server;
  a stored change becomes active only after a settings reload, which the provider tracks in `status.atProvider.reloadPending`;
  one provider instance writes at a time; generated files change only through `make generate`
- **Non-goals:** mail accounts, domains and other objects that can be deleted
- **Evidence:** UNKNOWN

A native [Crossplane](https://crossplane.io) provider for [Stalwart](https://stalw.art), written in
Go because no upstream provider exists. A **shared library** in the portfolio: the `platform`
cluster will consume it (a `Provider` CR + a provider config) and move the mail server's settings
to `Setting` resources as part of monorepo#5328. Until that lands, a startup apply and a
scheduled job still set them.

The canonical task menu lives **in the repo itself**: read the **`## Maintenance`** section of
`libraries/provider-stalwart/AGENTS.md` (on the submodule's latest `main`):
<https://github.com/devantler-tech/provider-stalwart/blob/main/AGENTS.md>. This card is a pointer
by design; the menu is maintained once, in the product's own `AGENTS.md`.

The standout recurring task is **tracking Stalwart's API**: when Stalwart ships a release, confirm
or retire the API behaviour the provider's `AGENTS.md` lists as assumed, and update the client and
its tests together. Never test against the live mail server: use a local one.

Shared cross-repo rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md).

## Roadmap & enhancement

Roadmap lives in **GitHub Issues** on `devantler-tech/provider-stalwart` (native `Epic` issue
types, sub-issues and milestones). To **advance** (resource coverage, test coverage, CI/CD health,
docs) follow [`product-engineering`](../../product-engineering/SKILL.md).
