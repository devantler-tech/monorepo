---
name: maintain-kturbine
description: Product card for devantler-tech/kturbine, the engine that runs a coding task on kagent with the best model for the money. Use when the Agentic Engineer selects kturbine.
---

# Maintain: KTurbine

- **Serves:** our own agents · **Outcome:** an accepted result for the least money: a cheaper model tries first, the repository's checks judge it, and a stronger one follows only if they fail ([README](https://github.com/devantler-tech/kturbine#readme))
- **Constraints:** kagent runs the agents; paid calls go through its meter and stay within a fixed budget; in doubt it stops; it opens drafts and never merges
- **Non-goals:** replacing kagent, which is a parked decision (devantler-tech/kturbine#9); choosing a new model order by itself
- **Evidence:** the engine's own records, once real tasks have run (devantler-tech/kturbine#6)

The open work is in the epic devantler-tech/kturbine#14. Read `work/product-planning.md` in the private handbook via the [advance guide](../../../guides/advance-work.md).

## Working on it

It is not a submodule. Clone it into a folder of your own, claim the issue, and open an ordinary draft PR **in that
repository**. Its own `AGENTS.md` has the commands and the rules.

## Authority boundary

- **No real run before its go:** the first one waits for a note on devantler-tech/kturbine#3.
- **Only the maintainer** enters a key, buys something, raises a budget, or allows private code to go to a new provider.
- **Public repository:** prices we pay, budgets, customers and server details stay out of it. It is public source code under
  PolyForm Shield, not open source.
- Deploying it belongs to the platform, and follows the platform's rules.
