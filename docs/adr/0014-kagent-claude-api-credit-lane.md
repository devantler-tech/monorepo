# ADR 0014: Run a budget-capped Agentic Engineer lane on kagent

Status: Accepted

Date: 2026-11-07

Reopens, under new economics: [ADR 0001](0001-kagent-agent-fleet-substrate.md)

Issue: [#4866](https://github.com/devantler-tech/monorepo/issues/4866)

**Shortened on 31 December 2026.** Dated figures about costs, runs and pace were left out. What was decided, and
when, still stands here. The earlier wording is in this file's Git history.

## Context

ADR 0001 rejected metered inference. A provider grant allowed a separate test of the
`agentic-engineering` plugin on kagent with a hard limit and no purchased credits.

kagent itself has changed since July. Release 1.0 (release candidate 3, 2026-11-06) runs Claude Code
as a native **harness**: the gateway injects the model key at egress so the key never enters the
agent's sandbox, `EgressPolicy` allow-lists destinations and injects other Secret-backed headers,
and plugins and skills are pinned to an immutable git commit. On 2026-11-07 it was compared with
`kubernetes-sigs/agent-sandbox` (sandbox pods only, with no agent runtime or credential injection),
McKinsey's ARK (v0.1.x), Dapr Agents (a Python framework that cannot host Claude Code) and rossoctl
(small and young). kagent remains the best fit.

## Decision

The maintainer decided on 2026-11-07:

1. **A third Agentic Engineer lane runs on kagent** in the platform cluster: instance
   `kagent-cluster`, writer namespace `kagent/*`, the Agentic Engineer role only. The Agent
   Improver stays on the host lanes.
2. **Model and budget.** The lane uses `claude-opus-5-5` only, with no fallback model, and never a
   Fable-family model. The original design limited individual runs and their frequency.
   The API workspace spend limit equals the grant. The lane stops when the grant runs out
   and never buys more.
3. **Identity.** The lane acts as the **Devantler Tech Engineering** GitHub App
   (`devantler-tech-engineering[bot]`, registered 2026-11-07), never as a personal account. Short
   installation tokens are injected at egress, so neither the App's private key nor a long-lived
   token enters the sandbox. Commits it pushes are signed.
4. **Federated model credential.** No long-lived Anthropic API key exists. Outside the agent's
   sandbox, a Kubernetes service-account token is exchanged through Anthropic workload identity
   federation for a short-lived access token, which kagent's gateway injects at egress. The
   federation rule pins one service account and one audience, and its workspace carries the spend
   limit. The cluster's issuer is registered with inline keys, which must be re-registered if the
   cluster's service-account signing key changes.
5. **One brain.** The harness loads the `agentic-engineering` plugin from the reviewed
   `libraries/agent-plugins` gitlink. The lane never runs a hand-copied or partial role.
6. **Suspended until ready.** The schedule stays suspended until every sub-issue of #4866 is done:
   the runtime, the identities, the image, whole-plugin loading and the canary run.

## Consequences

- The contract registers the lane now: the instance registry, the cadence table, the trust gate and
  an accepted billing route. Registration enables no route, child or fallback, and the schedule
  stays suspended.
- The lane coordinates with host lanes through the existing `agent-claim/<issue>` refs.
- The lane is the first workload of the sandboxed-runner epic
  ([#4853](https://github.com/devantler-tech/monorepo/issues/4853)) and the first user of the App
  identity ([#4601](https://github.com/devantler-tech/monorepo/issues/4601)). What it proves there
  informs the move of the host lanes.
- kagent's API is `v1alpha3` and 1.0 is not yet generally available, so versions are pinned exactly
  and upgrades are reviewed.
- Known gaps, each a sub-issue of #4866: kagent has no native schedule, so a `CronJob` invokes the
  agent over A2A; kagent's gateway injects Anthropic credentials as an `x-api-key` header while
  federated access tokens are bearer tokens, so the injection path must be proven; the Claude
  harness drops a dual-manifest plugin's agents, hooks and MCP servers
  ([kagent-dev/kagent#3388](https://github.com/kagent-dev/kagent/issues/3388)); and the Agent
  Improver cannot yet see transcripts produced inside the cluster.

## Alternatives considered

- **Claude Managed Agents with scheduled deployments.** Anthropic would host the loop and the
  sandbox, but the lane would leave the platform the portfolio already operates. The maintainer
  chose kagent in 2026-07 and asked for it again on 2026-11-05.
- **A GitHub Actions workflow running Claude Code.** Simple to schedule, but it has no gateway
  credential injection, puts the model key in the job environment and does not exercise the
  platform-hosted sandbox the agents are moving to.

## Amendments

- **2026-11-09.** The maintainer retired the trigger timeout. The workspace limit equal to the
  grant remained the only spend cap. The lane still stops when the grant runs out
  ([platform#5964](https://github.com/devantler-tech/platform/pull/5964)).
- **2026-11-10: kagent's own scheduled runs replace the CronJob.** The first known gap under
  *Consequences* was wrong: kagent has had native scheduled runs since 2026-09-09
  ([kagent-dev/kagent#2741](https://github.com/kagent-dev/kagent/pull/2741)), before the release
  candidate the lane runs. The maintainer chose to switch to them. Each run is a kagent session shown
  in the kagent UI with the schedule's history, and the lane no longer needs its own trigger. kagent
  keeps a schedule in its database rather than as a Kubernetes resource
  ([kagent-dev/kagent#2853](https://github.com/kagent-dev/kagent/issues/2853)), so a Job applied by
  Flux writes it from the platform repository. kagent cancels a run at its execution deadline, so
  the deadline is set to ten years to keep the 2026-11-09 amendment. The schedule stays paused until
  every sub-issue of #4866 is done
  ([platform#5999](https://github.com/devantler-tech/platform/pull/5999)).
- **2026-11-15.** The maintainer enabled a trial while some of the prerequisites in decision 6
  were still open. These included App token injection, tooling, plugin loading, checkout hooks
  and overlays, Go modules, claim refs and review markers. The workspace limit stayed in force
  ([platform#6340](https://github.com/devantler-tech/platform/pull/6340)).
- **2026-11-29: the pace uses the whole credit.** The maintainer replaced decision 2's one run a day with a pace that
  uses the grant ([platform#6834](https://github.com/devantler-tech/platform/issues/6834)).
  The lane store lease expires after four hours except during a memory upload.
  Never hand off a partial upload. At this stage the lane still allowed only one concurrent run,
  one model and the workspace spend limit as the only spend cap.
- **2026-12-01.** The pace for December was set from what the November runs used, and is checked again on the 20th of
  each month ([platform#6923](https://github.com/devantler-tech/platform/pull/6923)).
- **2026-12-06: the lane runs the Agent Improver too, and on the Claude subscription.** Decision 1
  kept the Agent Improver on the host lanes. ADR 0015 moves both roles of every provider into the
  cluster, so the `kagent-cluster` instance now holds the Agent Improver role as well, with one Agent
  and one schedule for each role and provider (cadence guide, *The kagent lane*). This record still
  governs the `claude-api` schedule. Keep the subscription route separate.
- **2026-12-08: the credit ran out.** The provider refused runs at the workspace limit, and both schedules waited paused
  for the next billing cycle ([platform#7354](https://github.com/devantler-tech/platform/pull/7354)). The two can now
  overlap. Every run is a whole run of its role, with no focus runs. The run's memory is its role's store, which every provider shares and the harness
  restores and saves (durable memory guide), so the harness, not the run, now keeps the lease rules of
  the 2026-11-29 amendment. The one model and the workspace limit as the only spend cap are unchanged.
- **2026-12-08: the schedules resume** at a lower pace (maintainer decision 2026-12-08). The provider
  continues to refuse runs while the grant is exhausted. A refusal ends the run immediately.
- **2026-12-30: no model family is barred.** Decision 2 ruled out every Fable-family model. The maintainer
  dropped that rule: KTurbine's evidence decides whether a model is worth it, as for every other model. The
  lane's fixed model, its missing fallback and the workspace limit as the only spend cap are unchanged.
