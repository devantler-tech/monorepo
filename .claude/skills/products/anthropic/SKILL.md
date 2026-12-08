---
name: maintain-anthropic
description: Product card for devantler-tech/anthropic, the Anthropic tenant — the suite's Anthropic Console objects (the kagent lanes' workspace, service account, and the federation issuer and rule the model proxy signs in with) as Crossplane managed resources for provider-anthropic, reconciled by the platform. Use when the Agentic Engineer selects anthropic.
---

# Maintain: Anthropic Console objects

- **Serves:** the kagent lanes, whose only way to call the Claude API is the federation rule this repository declares · **Outcome:** every declared Console object matches the reviewed desired state ([README](https://github.com/devantler-tech/anthropic#readme), root `AGENTS.md` Stack map)
- **Constraints:** no Anthropic ID, API key or token ever goes in Git; objects are adopted by name; the `platform-prod` issuer is only ever observed, and CI enforces it; whoever changes `deploy/` acts as an Anthropic organization admin once the platform applies it
- **Non-goals:** Claude use in general, or Anthropic setups outside this suite (README, Stack map)
- **Evidence:** UNKNOWN

The canonical maintenance procedure lives in the **`## Maintenance`** section of
`infrastructure/anthropic/AGENTS.md` on the submodule's latest `main`:
<https://github.com/devantler-tech/anthropic/blob/main/AGENTS.md>.

Shared cross-repository rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md). This card is a
thin pointer by design so the product contract remains authoritative for every engineering tool.

**Validate before every PR:** render with `kubectl kustomize deploy` and check the result against the
Crossplane provider schema the platform pins, as the repository's `AGENTS.md` describes. The
provider itself is [provider-anthropic](../provider-anthropic/SKILL.md); a change that needs a new
resource kind or field starts there.
