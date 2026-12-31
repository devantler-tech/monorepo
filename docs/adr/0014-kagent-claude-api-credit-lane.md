# ADR 0014: Run a budget-capped Agentic Engineer lane on kagent

Status: Accepted

Date: 2026-11-07

Reopens, under new economics: [ADR 0001](0001-kagent-agent-fleet-substrate.md)

Issue: [#4866](https://github.com/devantler-tech/monorepo/issues/4866)

## Context

ADR 0001 proposed kagent as a hosted substrate for the Agentic Engineer. It was rejected on
2026-09-10 because pay-per-token inference at the measured run shape cost about 73 times its cap:
spend grew with every scheduled run, and flat-rate subscriptions were far cheaper.

On 2026-11-05 the maintainer reported a new input: a **$200 monthly Claude API credit**. The credit
refills each month and is not a meter he pays per token. He asked for a kagent lane that runs the
`agentic-engineering` plugin as another scheduled engineer.

At the measured median run (about 43 million input tokens, 98% of them cache reads, and 310 thousand
output tokens), one full run costs about $19 on Claude Opus 5.5, $14 on Claude Sonnet 5.5 and $4 on
Claude Haiku 5.5. The credit therefore buys about ten full Opus runs a month, so the lane must be
budgeted rather than run on the host lanes' hourly cadence.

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
   Fable-family model. It runs once a day, each run capped at about $6, so at most about $190 a
   month. An API workspace spend limit equal to the credit is the hard stop. When the credit runs
   out the lane stops; it never buys more.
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
- Each run does about a third of a full survey-and-ladder pass. The lane suits finishing and
  focused rung 1 to 3 work more than wide surveys, and it shares claims with the host lanes through
  the existing `agent-claim/<issue>` refs.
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

- **Keep the credit unused.** Wastes a recurring, already-granted budget.
- **Spend the credit on the host lanes' Claude runs.** The host lanes use the subscription, so the
  credit would add little there and would not advance sandboxing or the App identity.
- **Claude Managed Agents with scheduled deployments.** Anthropic would host the loop and the
  sandbox, but the lane would leave the platform the portfolio already operates. The maintainer
  chose kagent in 2026-07 and asked for it again on 2026-11-05.
- **A GitHub Actions workflow running Claude Code.** Simple to schedule, but it has no gateway
  credential injection, puts the model key in the job environment and does not exercise the
  platform-hosted sandbox the agents are moving to.

## Amendments

- **2026-11-09: no per-run time limit.** Decision 2 capped each run at about $6, enforced as a
  20-minute cancel by the trigger. The maintainer replaced that cap: a run that is cancelled
  mid-task wastes what it has already spent, and a real engineering run needs longer. A run now goes
  until the agent ends it, and the Anthropic workspace spend limit equal to the credit is the lane's
  only spend cap. The lane still runs at most once a day and stops when the credit runs out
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
- **2026-11-15: the daily run is on for a trial.** Decision 6 kept the schedule suspended until
  every sub-issue of #4866 was done. Seven manual runs came first, and the last two finished every
  step on their own. The 2026-11-15 run measured the first full per-run cost, about $3.80 with its
  survey subagent, so a trial of about half a month costs about $60 at that rate. The maintainer
  turned the daily run on for that trial while sub-issues stay open, among them the GitHub App's
  egress injection, the harness tooling, whole-plugin loading, the checkout-based hooks and
  overlays, Go modules, claim refs and review-request markers. The maintainer would rather the lane
  did the work it judges important and stopped when that was done. The lane still runs at most once a day,
  and the workspace spend limit stays its only spend cap
  ([platform#6340](https://github.com/devantler-tech/platform/pull/6340)).
- **2026-11-29: the pace uses the whole credit.** Decision 2 and every amendment so far kept the lane
  to one run a day. By 29 November it had used about $30 of that month's $200, and unused credit is
  lost at the end of the month. The maintainer asked that the rest of November's credit be used before 1
  December and the whole $200 every month after. The lane's pace is now two runs a day, about $180 a
  month at the measured $3 a run. Until 1 December it starts one every half hour. What those runs
  cost, and whether the limit stops them, decides the pace from December on, which rises until the
  whole credit is used
  ([platform#6834](https://github.com/devantler-tech/platform/issues/6834)). The 05:15 run is the full run loop. The
  others are focus runs: one piece of work at a time, with no survey, since the host lanes already survey
  the portfolio every half hour and repeating that would spend the credit without adding anything
  (cadence guide, *The kagent lane*). Because reaching the limit now ends a run most months, the
  lane store's lease lapses after four hours instead of waiting for a restart of the store, except
  while a run uploads its memory, which must never be handed on half written. One run
  at a time, the one model and the workspace limit as the only spend cap are unchanged.
- **2026-12-01: two runs a day, and the limit not reached.** The 54 runs of 29 and 30 November cost
  $2.84 on average, and November ended with about $20 of its credit unused. No run reached the
  workspace limit, so the amendment above's expectation, that reaching it ends a run most months, has
  not been observed yet. December's pace is two runs a day, about $175 a month
  ([platform#6923](https://github.com/devantler-tech/platform/pull/6923)). What will be left is
  measured on the 20th of each month, and the pace raised for the rest of that month when more than
  $10 would go unused (cadence guide, *The kagent lane*).
- **2026-12-06: the lane runs the Agent Improver too, and on the Claude subscription.** Decision 1
  kept the Agent Improver on the host lanes. ADR 0015 moves both roles of every provider into the
  cluster, so the `kagent-cluster` instance now holds the Agent Improver role as well, with one Agent
  and one schedule for each role and provider (cadence guide, *The kagent lane*). This record still
  governs the `claude-api` schedule. The Claude subscription's schedules start at a low pace, because
  no kagent run can read the weekly allowance it shares with the maintainer's own sessions yet
  (maintainer decision 2026-12-06).
- **2026-12-08: the credit ran out, and the schedules wait paused.** December's credit ran out on 4
  December, far sooner than the 2026-12-01 estimate of two runs a day: from then on every run stopped
  at the provider with a credit or spend limit error, so the workspace limit has now been seen to hold.
  Both `claude-api` schedules, the Engineer's and the
  Improver's, wait paused for the next billing cycle at times that start ten runs a day
  ([platform#7354](https://github.com/devantler-tech/platform/pull/7354)), so the change that resumes
  them first sets their pace by the credit rule (cadence guide, *The kagent lane*). The two can
  overlap, so the lane no longer runs one at a time. Every run is now a whole run of its role, with no
  focus runs. The run's memory is its role's store, which every provider shares and the harness
  restores and saves (durable memory guide), so the harness, not the run, now keeps the lease rules of
  the 2026-11-29 amendment. The one model and the workspace limit as the only spend cap are unchanged.
- **2026-12-08: the schedules resume at one Engineer run a day and one Improver run a week.** The
  credit rule asks for fewer runs than December's two a day, so the Engineer runs once a day and the
  Improver once a week, about 35 runs a month (maintainer decision 2026-12-08). The schedules are no
  longer paused: until the next billing cycle brings the credit back, the provider refuses each run,
  which ends at once at no cost, so the lane starts again with no further change. The 20th-of-the-month
  measurement still raises the pace when more than $10 would go unused.
- **2026-12-30: no model family is barred.** Decision 2 ruled out every Fable-family model. The maintainer
  dropped that rule: KTurbine's evidence decides whether a model is worth it, as for every other model. The
  lane's fixed model, its missing fallback and the workspace limit as the only spend cap are unchanged.
