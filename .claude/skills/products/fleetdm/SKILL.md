---
name: maintain-fleetdm
description: Product card for devantler-tech/fleetdm, the FleetDM GitOps configuration for devantler-tech device management. Use when the Agentic Engineer selects fleetdm.
---

# Maintain: FleetDM device config

- **Serves:** the suite's enrolled Macs and other managed devices · **Outcome:** they are configured and checked as the FleetDM GitOps files declare (root `AGENTS.md` Stack map)
- **Constraints:** read the repository's visibility live; while it is private, nothing from it reaches a public surface (below)
- **Non-goals:** device management in general (Stack map)
- **Evidence:** UNKNOWN

`infrastructure/fleetdm` is the tracked submodule of `devantler-tech/fleetdm`, which holds
the FleetDM configuration for the suite's managed devices as GitOps-managed files.

**Read the repository's visibility live before every run touches it** —
`gh api repos/devantler-tech/fleetdm --jq .private` — never from this card or from memory. The
portfolio map deliberately records no visibility. Then initialise the submodule with the monorepo's
submodule helper and read `infrastructure/fleetdm/AGENTS.md`; that repository contract owns its
validation, apply flow, and protected-file guidance.

While the live read says private, nothing from the repository reaches a public surface. Its issues
are not boarded on project 5 (adding private work to the public board is a maintainer decision), and
no file content, CI detail, validation output, or device inventory enters a public issue, PR body,
comment, or report. Should the repository become public, its open issues join the ordinary board
sweep. Work there remains API-first; code changes use ordinary draft PRs in that repository.

Shared cross-repository rules are in the monorepo `AGENTS.md`; its Portfolio and Stack maps route
managed-device needs here. The site lists this repository as internal infrastructure (`infra` in
the Active Projects submodule marker), not as a public project.

## Roadmap & enhancement

The roadmap lives in **GitHub Issues** on `devantler-tech/fleetdm`. Follow [`product-engineering`](../../product-engineering/SKILL.md), keeping findings private.
Read `work/product-planning.md` in the private handbook via the [advance guide](../../../guides/advance-work.md).
