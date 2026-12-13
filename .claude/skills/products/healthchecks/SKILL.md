---
name: maintain-healthchecks
description: Product card for devantler-tech/healthchecks, the Healthchecks tenant — the suite's Healthchecks checks (the cluster heartbeat and other dead-man checks) as Crossplane managed resources for provider-healthchecks, reconciled by the platform. Use when the Agentic Engineer selects healthchecks.
---

# Maintain: Healthchecks checks

- **Serves:** the maintainer, who is told when the platform stops · **Outcome:** every check and its alert channel match the reviewed desired state ([README](https://github.com/devantler-tech/healthchecks#readme), root `AGENTS.md` Stack map)
- **Constraints:** a check's UUID, its ping URL and the API key are secrets and never go in Git; a check is created from Git, never adopted by UUID; changing live checks needs the platform
- **Non-goals:** uptime monitoring in general, or Healthchecks setups outside this suite (README, Stack map)
- **Evidence:** UNKNOWN

The canonical maintenance procedure lives in the **`## Maintenance`** section of
`infrastructure/healthchecks/AGENTS.md` on the submodule's latest `main`:
<https://github.com/devantler-tech/healthchecks/blob/main/AGENTS.md>.

Shared cross-repository rules are in the monorepo [`AGENTS.md`](../../../../AGENTS.md). This card is a
thin pointer by design so the product contract remains authoritative for every engineering tool.

**Validate before every PR:** render with `kubectl kustomize deploy` and check the result against the
Crossplane provider schema the platform pins, as the repository's `AGENTS.md` describes. The
provider itself is [provider-healthchecks](../provider-healthchecks/SKILL.md); a change that needs a
new resource kind or field starts there.
