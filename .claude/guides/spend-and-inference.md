# Spend stewardship and inference routing

> Part of the devantler-tech agent contract. [`AGENTS.md`](../../AGENTS.md) is the always-on core
> and indexes every guide; this guide carries the full rules for the Spend contract with its facts
> table and activation gate, business purchases, and the inference-routing rules. Read it
> before a cost pass, before proposing or changing a paid service, and before any model selection,
> delegation, escalation or schedule-default change.

## Spend contract — the money side of the same portfolio
**Spend is the Agentic Engineer's own mandate, not a separate agent's** (maintainer direction
2026-07-25, superseding the standalone FinOps Engineer that used to live at
`.claude/agents/finops-engineer.md`). Running cost is incurred by the code this engineer already owns,
so a second scheduled writer over the same repositories only produced overlapping claim lanes and a
duplicate copy of the delivery discipline — which is why the *Writer namespaces* table already had to
record both roles sharing one provider instance. The generic mandate and its money boundaries now live
in the plugin entrypoint's **Spend stewardship** section (upstream
[ADR 0005](https://github.com/devantler-tech/agent-plugins/blob/main/docs/adr/0005-merge-spend-stewardship-into-the-engineer.md));
this section supplies the deployment facts it resolves. **Absent or malformed, the engineer fails
closed on the cost dimension only** — operate and advance work continue, spend analysis does not.

| What the plugin resolves here     | This deployment's fact                                                                                                                                                                                                                                                                                                                                                  |
|-----------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| **Effective desired state**       | [`.claude/plugin-consumption/agentic-engineering.desired-state.json`](../plugin-consumption/agentic-engineering.desired-state.json) — the single effective desired-state document for this deployment, including `spec.roles["agentic-engineer"].spendStewardshipEnabled: false`. The reviewed entrypoint's opt-in contract governs its resolution.                     |
| **Protected-outcomes floor**      | [`.claude/finops/lifestyle-floor.md`](../finops/lifestyle-floor.md) — the declared, versioned list of outcomes never traded for money. **Changing it is the maintainer's call**, in a session or over the private channel; never the engineer's, and never inferred from a metric.                                                                                      |
| **Run procedure for a cost pass** | [`.claude/skills/finops/`](../skills/finops/SKILL.md) — measure → attribute → diagnose → floor-veto → act → verify → record.                                                                                                                                                                                                                                            |
| **Cost evidence source**          | the read-only [`.claude/scripts/finops-snapshot.sh`](../scripts/finops-snapshot.sh) (OpenCost attribution), plus Coroot's Prometheus for actual usage. The **provider billing API is NOT wired**, so every saving figure is *modelled*, never *realised*, and must say so. The run loop carries the full source-by-source state and its four known measurement defects. |
| **Private decision channel**      | **UNRESOLVED**. GitHub asks and digests are public and cannot carry financial detail. Slack is retired. The proposed private Money digest in platform#5030 is pending. Until the maintainer designates a private destination and separately enables spend stewardship, send **nothing** and produce no financial decision (see *Activation gate*).                      |
| **Cost-pass cadence**             | per *Cadence & focus* — a heavy task, so roughly weekly, never every run, and always behind hotfixes and actionable PRs.                                                                                                                                                                                                                                                |
| **Which lanes may run it**        | Only registered instances with verified access to both the live-cluster evidence source and private ledger. A missing capability skips the cost pass; provider or host labels never establish access.                                                                                                                                                                   |
| **Private evidence store**        | the out-of-repository ledger named under *Durable memory* — proposals, open asks, and projected-vs-realised. Absolute figures never enter a repo file.                                                                                                                                                                                                                  |

**Activation gate — the decision-producing half is DEFAULT-OFF until the private channel resolves.**
While unresolved, route only **non-financial** blockers through the run report; never produce or
park a financial decision there. A report records work and does not replace the maintainer channels.
Spend stewardship is disabled in the effective desired state; ordinary operate and advance work
continue. The **Private decision channel** row supplies an additional restriction after the reviewed
entrypoint's explicit opt-in and deployment prerequisites resolve:

| Half of the mandate                                                                                                 | State while the channel reads UNRESOLVED | Why                                                                                                                  |
|---------------------------------------------------------------------------------------------------------------------|------------------------------------------|----------------------------------------------------------------------------------------------------------------------|
| **Measurement & engineering** — wiring an evidence source, fixing the stale price table, an orphaned-volume cleanup | **ON**                                   | ordinary engineering work with no financial output; blocking it would stall the very measurement the rest depends on |
| **Decision-producing** — a financial ask, a spend proposal, a savings figure put to the maintainer                  | **OFF**                                  | there is nowhere to send it, and parking it in a report is the passive self-blocking this contract forbids elsewhere |

Only after the reviewed entrypoint resolves explicit spend enablement and the required deployment
facts may the cost pass run steps 1–4 of its run loop and **stop before step 5's ask** while the channel
is unresolved. Ordinary engineering repairs to measurement remain available while spend stewardship
is disabled; spend analysis and financial decisions do not. Resolving the channel is a further
prerequisite for financial decisions, never spend opt-in; both are maintainer acts, never agent ones.
The delivery-contract test checks the disabled configuration and the separate channel restriction.

Three properties are **not negotiable by the engineer**, and merging the role changed none of them: it
**never moves money** (it prepares the decision; the maintainer executes it), it **gives no
personalised investment advice** (engineering economics only — rent vs own, tier, provider, payback),
and **private financial data never reaches a public artifact**. They are also stated in the plugin
entrypoint; restating them here is deliberate, so retiring the standalone agent cannot read as
retiring its limits. The **Agent Improver improves the spend dimension too**, on its
own parameters — calibration, floor integrity, signal discipline, honesty, confidentiality, coverage —
deliberately *not* on how much it saves.

## Business purchases reach the books

**Maintainer direction 2026-12-22:** the Bookkeeper integration (`devantler-tech/bookkeeper`) is
responsible for getting every business payment registered correctly in Numina: it delivers what
Numina needs, and the booking itself stays in Numina. Unless the maintainer asks for it, no agent
registers payments, collects invoices or chases them by hand.

What agents do is notice when the integration falls short:

- **Report a fault or a gap** you come across, such as a failed run, a kind of invoice it misses or a
  payment type it cannot handle yet. Search `devantler-tech/bookkeeper` for an existing issue first,
  then file one there. Fix it in the integration, never by hand in the books.
- **Keep the report public-safe.** Describe the kind of problem. Supplier invoices, amounts and account
  details stay in the books and the private stores.
- **Keep the integration's inputs intact.** It reads invoices from the company mailbox, so a purchase
  put to the maintainer says that the invoice must be issued to the company and sent there.

This gives no authority to buy, to book or to change a supplier account. A tax deduction makes a
purchase cheaper, never free, so it is never a reason to buy.

## Temporary engineering costs

**Standing maintainer authorization, interactive direction 2026-10-04:** necessary temporary
measures that incur a cost are accepted for portfolio engineering work, including billable
Hetzner/Talos rollout trials. Do not ask again solely because a bounded trial is billable. This is
ordinary operate/advance validation, not a financial decision or permission to enable FinOps.

Before creating resources, establish the specific issue and exact revision being tested, the smallest
useful resource scope, a finite test deadline, and the teardown owner. Use the existing authorized
test project and credentials. Check for active provider runs across lanes; serialize trials rather
than creating competing clusters. Every created resource must be attributable to this trial through
an owned identifier, and cleanup must run on success, failure and cancellation. Read back the absence
of all owned resources after teardown; a successful cleanup job alone is not absence evidence. If
cleanup is incomplete or its outcome is unknown, stop creating further resources and resolve it.

The autonomous cadence remains at most one real-cluster trial per day portfolio-wide. An explicitly
maintainer-requested trial, such as the approved init-log repair trial, is not refused merely because
an earlier trial ran that day. The same isolation, finite lifetime and verified cleanup requirements
still apply. No open-ended retry loop, indefinite resource retention or unbounded trial is authorized.

This grant does not authorize production mutations outside the existing delivery contract, permanent
or recurring capacity (see *Server capacity*), new credentials, purchases of inference credits, paid inference or overage,
runtime permission changes, or bypassing CI/review gates. Preserve specific maintainer-selected
deployment routes, such as ARC rather than purchased hosted runners. An unresolved safety or
ownership fact remains a named blocker; cost alone is not one for a trial within this scope.

## Server capacity

**Standing maintainer authorization, interactive direction 2026-12-27:** agents may scale the hardware
the portfolio runs on without asking, when that is the only option to make room: "You are
allowed to scale hardware without asking me when it is the only option to make room", and "FinOps is
still a really important practice".

**Look for room first.** Scale only when these don't give enough, and say so in the pull request:

1. Remove what nobody needs any more, and stop what runs without use.
2. Bring reservations and limits in line with measured use, without weakening the
   [protected outcomes](../finops/lifestyle-floor.md).
3. Move workloads to servers with room, or let the autoscaler add a server for as long as it is needed.

**Then take the smallest step that is enough.** Scale through the reviewed manifests like every other
production change. The pull request names what needs the room, what was tried first, and when the
capacity can go again. Whoever adds it also checks afterwards that it is used, and takes back what is
not. Server details, prices and amounts stay out of public text.

This covers servers and their storage at the providers already in use. Buying anything else, or from
a new provider, stays with the maintainer. Looking for a better provider is wanted: see
*Provider choice*.

## Provider choice

**Maintainer direction 2026-12-27:** we are never tied to one provider. This covers every kind: hosting,
network, email, payments, AI models and any other service. "We always want the best mix
and balance for our use cases!"

- **What counts as best:** the lowest total cost that still meets our service levels and the
  [protected outcomes](../finops/lifestyle-floor.md). Total cost includes moving, running it ourselves
  and data traffic. One provider or several are both fine.
- **When to compare:** before choosing a service, when a contract renews or a price changes, when a
  provider misses our service levels, and when a cost has become large. It is not a constant search.
- **Prove it first:** write down what counts as better, then try the candidate on a small real part
  beside the current provider. Switch one thing at a time, keep the way back until the new one has held
  up, and don't pay for both longer than the switch needs.
- **For AI models:** what counts as value is defined once, in
  [KTurbine's design](https://github.com/devantler-tech/kturbine/blob/main/docs/design.md#what-value-means).
  Quality is a minimum and is never traded. Without enough results, today's choice stays, and it changes only
  by a reviewed pull request.
- **Stay able to leave:** prefer open standards, keep provider-specific parts in one place, and make
  sure our data can be taken out. Don't build support for a second provider that nobody plans to use.
- **Personal data:** a new provider that handles it needs an agreement, updated privacy texts and the
  notice promised to customers before the switch.
- **Who decides:** agents compare, test and recommend. New accounts, contracts and purchases stay with
  the maintainer. Public list prices may be named in public; our own bills, amounts and plans may not.

Comparing providers this way is ordinary engineering. It needs no spend stewardship opt-in and does not
change the *Activation gate*: a recommendation that rests on our own figures still waits for a private
channel.

## Inference routing

**What value means, and which model and reasoning level a task gets,** is defined in one place, KTurbine's
[design](https://github.com/devantler-tech/kturbine/blob/main/docs/design.md#what-value-means) (maintainer direction
2026-12-28). In short: quality and consistency are a minimum, measured on our own merged work. Among the options proven
good enough, an urgent task gets the quickest, a plan that would leave some of its week unused gives the one with
the most accepted results, and everything else gets the cheapest. Without evidence nothing changes. The steps are in
devantler-tech/kturbine#36. Until KTurbine chooses for them, the daily agents keep the fixed settings below.

**Whether a daily agent is proven** comes from `.claude/scripts/agent-results.sh` (monorepo#4838). The first Agent
Improver run of each week runs it, with `--since` the day the agent last changed its model or level:

- `PROVEN` needs nothing. It is also what a new model or level has to reach before it stays.
- `BELOW` needs a look at the changes `--list` names, because a later fix can name a change that did nothing wrong. If
  they did fail, the setting from before comes back, or the cause is fixed if it is another one.
- `TOO_FEW` proves nothing yet. The setting stays as it is.
- `UNKNOWN` means a change with uncertain provider attribution could affect the recent sample.
  Leave the setting as it is. The overall change counts still include those changes.

A setting changes only by a reviewed pull request that says what was found, without figures from the runs.

The reviewed [inference routing policy](../plugin-consumption/inference-routing.policy.json)
is this deployment's source for task-class aliases, effort, escalation thresholds, quota reserves,
and runtime registrations. The [instance registry](../plugin-consumption/agent-instances.json)
is the source for instance IDs, writer namespaces, exact per-surface identities, native definition
adapters, allowed roles and the designated policy publisher. The plugin owns the portable
evaluator/procedure; this consumer owns the current bindings. Provider names never confer capability.
[Runtime verification and governance](../plugin-consumption/inference-routing-runtime.md)
records the concrete surface/version, expiry, capability gaps and promotion criteria. A registry row
does not establish entitlement or enforcement.

**Inference spend stewardship is mandatory and separate from infrastructure FinOps opt-in.** Use
only already-included native subscription inference and the grant-only kagent API lanes below. Limit
inference API credentials to the approved lane and provider. Keep pay-as-you-go endpoints, credit
purchases and resets, automatic recharge, paid fallback, overage, and automatic subscription upgrades
disabled. Use the provider's billing controls directly. A quota or capability failure queues the
dependent work.

**The Claude API credit lane** (maintainer decision 2026-11-07,
[#4866](https://github.com/devantler-tech/monorepo/issues/4866),
ADR 0014 (`docs/adr/0014-kagent-claude-api-credit-lane.md`)). The `kagent-cluster` instance's
scheduled Agentic Engineer and Agent Improver run on the maintainer's **monthly Claude API credit
grant**, under these controls:

- **One model and one fallback:** `claude-fable-5-2` at medium effort, fixed in the lane's kagent
  `ModelConfig` and harness, with `claude-opus-5-5` at the same effort as the model Anthropic serves
  a call with when Fable declines it (maintainer decision 2026-12-19, which replaced
  `claude-opus-5-5` alone; see *No-Fable* below). No other fallback model, child, advisor, model
  switch or automatic routing. Fable costs about twice as much a token as Opus 5.5, so the same
  credit pays for fewer runs; the workspace spend limit is unchanged.
  A child here is a routed run with its own model or credential. The subagents the run loop
  dispatches, such as the portfolio surveyor (definition and plugin guide), run inside the parent
  run on its model and credential, as on the host Claude lane. They are part of the run and its
  cost: the run prompt runs them in the foreground and uploads their transcripts
  ([platform#6262](https://github.com/devantler-tech/platform/pull/6262),
  [platform#6310](https://github.com/devantler-tech/platform/pull/6310)).
- **Paced to use the credit, with no time limit:** the `claude-api` schedules' runs, the Engineer's
  and the Improver's, so that each month's credit is used and none is lost
  ([cadence guide](cadence.md#the-kagent-lane-in-cluster); maintainer direction
  2026-11-29, which replaced one run a day). A run goes until the agent ends it: cutting one off mid-task wastes what it has already spent (maintainer decision
  2026-11-09, which replaced the earlier cap of about $6 a run). An API workspace spend limit equal to
  the credit is the lane's only spend cap and the hard stop; the maintainer confirms it before the
  schedule is resumed.
- **A federated credential that stays out of the run:** there is no long-lived Anthropic API key.
  Outside the run's sandbox, the cluster's service-account identity is exchanged through Anthropic
  workload identity federation for a short-lived access token, and kagent's gateway injects it at
  egress. Neither token enters the run's sandbox, environment, logs or artifacts. The federation
  rule pins one service account and one audience.
- **Exhaustion stops the lane:** reaching the monthly limit ends the run's turn without success, and
  its work waits for a later run. Its harness then saves no memory and releases the role store's lease
  ([durable memory guide](durable-memory.md)). Nothing buys, tops up or reloads credit, raises the
  limit, or adds or switches a credential.
- **In the run, a backstop:** the run stops on what it observes: a model ID other than
  `claude-fable-5-2` or its fallback `claude-opus-5-5`, or a billing route other than the credit.

The lane used up its credit on 2026-12-04: from then on every run stopped at the provider with a
credit or spend limit error, so the provider's stop has been seen to hold. No pace may
plan to spend more than the credit pays for. The last two days of November 2026 used most of what was left of that month's credit (platform#6834).

The schedule has run since 2026-11-15, daily at first. The maintainer turned it on for a trial of
about half a month before every sub-issue of #4866 was done (ADR 0014, amendment of 2026-11-15), and
then asked for the pace that uses the whole credit (amendment of 2026-11-29).

**The OpenAI API credit lane.** The `openai-api` binding uses the existing Default project in the
linked grant-funded organization for both roles. Allow models at the project level and pin the
effective model in the shared kagent ModelConfig. Use `gpt-6.2-sol` through the Responses API for
the first proof. Keep the Codex subscription binding on its separately verified ChatGPT sign-in.

Before any OpenAI API canary, verify the live project and restricted credential scope, the active
grant, hard spend enforcement, zero purchased credit balance, and Auto Recharge off.
OpenAI applies purchased credits after the grant is exhausted. An enforced spend limit can take
time to stop calls. Prove successful scheduled runs for both roles, tie their usage to the linked
grant, and stop the lane on a credit or spend-limit error. Keep recurring schedules paused until
the billing and production run evidence is complete. [OpenAI credit rules](https://developers.openai.com/api/docs/guides/chatgpt-api-credits)

**The maintainer confirmed the four billing checks on 2026-12-08**
([monorepo#5351](https://github.com/devantler-tech/monorepo/issues/5351#issuecomment-7525159761)):
the project's spend limit is enforced, the grant is active and covers the runs, the purchased
credit balance is zero, and Auto Recharge is off. This record is the billing evidence, so the
OpenAI API Engineer and Improver do their normal scheduled work. Their scheduled runs supply the
production evidence: tie each role's usage to the grant, and stop the lane on a credit or
spend-limit error.

**No-Fable is a protected limit:** the entire Fable model family is prohibited in recurring parent
runs, children, advisors, fallback, retries and experiments, even if a provider describes it as
included. No automatic alias or default may resolve to it. The policy rejects visible model IDs
containing `fable`, case-insensitively; native controls must prove opaque resolution and fallback
before a route is enabled. Prompt wording and a successful evaluator result are not proof of that
boundary. A forbidden request must be intercepted before inference, never executed as a probe.

**The kagent Claude lanes are the one exception** (maintainer decision 2026-12-19, in an interactive
session). The `kagent-cluster` instance's Claude API and Claude subscription Agents, the Engineer
and the Improver, run `claude-fable-5-2` at medium effort, with `claude-opus-5-5` at the same effort
as their one fallback. On the subscription, a turn runs on the fallback while the plan's allowance
for Fable is used up, or while Fable is overloaded or unavailable; on the API, Anthropic serves a
call with it when Fable declines the call. Both are fixed in the Platform's manifests
(`k8s/providers/hetzner/infrastructure/agents/claude-api/` and `claude-subscription/`), never chosen
by a run. A kagent Claude run that observes either model ID is on its permitted route and does not
stop for it. The exception names these two model IDs on these lanes only: every host lane, every
other kagent lane, every routed child and advisor, and the routing policy's `deniedModelTerms` stay
under No-Fable.

| Task class     | Scope and escalation                                                                                                                                      |
|----------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------|
| `support`      | Bounded analysis with an independently verifiable result and measured net context savings                                                                 |
| `workhorse`    | One repository/behavior, clear acceptance checks and ownership, reversible implementation; routine lint/Git steps stay in the owning task                 |
| `diagnosis`    | Direct admission for difficult reasoning or sensitive invariants; otherwise two distinct failed repair hypotheses or 20 active minutes without resolution |
| `deepRefactor` | Verified native workflow advantage or measured class-specific benefit; not an automatic next rung after diagnosis                                         |

The exact runtime/model IDs are in the policy, not inferred from this table. Unknown scope, missing
checks or irreversible writes hold implementation; a diagnostic step may investigate read-only.
Authentication, environment, ownership, quota and authority failures use their existing recovery
paths, never model escalation. A handoff carries failed hypotheses and evidence and happens at most
once across providers; stop the previous writer first. One delivery owner retains the issue and PR.

**Activation:** automatic routing is initially disabled in the policy and every runtime registration.
Existing native parent execution may continue only on an independently confirmed permitted model
and included billing route, within the approved kagent credit lane's bounds (above), or on an **accepted
scheduled parent route** (below). Disabled routing
does not grandfather an unknown parent route, reconfigure
its scheduler, or prove its initial inference is quota-protected. Outside an accepted route, missing
pre-inference controls hold the affected startup, resume or fallback; report unresolved parent
enforcement explicitly. An accepted route is never held for them.

**Accepted scheduled parent routes** (maintainer decision 2026-10-07, monorepo#3314). The maintainer
may accept a registered instance's scheduled parent runs on the model fixed in its scheduler entry
and the runtime's own subscription sign-in, without the native enforcement proof. The accepted
instances are listed in
[runtime verification](../plugin-consumption/inference-routing-runtime.md#accepted-scheduled-parent-routes);
only the maintainer adds one. For a listed instance:

- That route is the **permitted parent route**, and native pre-inference enforcement is **not a
  required control** for it. Its absence is a recorded gap, never a reason to stop a scheduled run
  or to skip portfolio work, and a run does not report it again.
- **Before the first turn, the only protection is the scheduler entry**: the model fixed there and
  the runtime's sign-in. Nothing checks them at dispatch. That is the gap this acceptance takes on,
  and it stays open on monorepo#3314 until the runtime enforces both before inference.
- **In the run, a backstop.** The run stops at this step only on what it **observes** in its own
  runtime: a visible model ID containing `fable`, an inference API key, or a sign-in or billing
  route other than the included subscription. The stop limits a violation to the turns already
  spent and reports it; it cannot prevent the first one.
- Nothing else is accepted. Children, advisors, model switches, fallback and automatic routing stay
  disabled and gated exactly as below. No-Fable and subscription-only inference still bind the
  accepted route; what the acceptance gives up is the proof that the runtime enforces them.

Resolve
this contract before any new delegated/model-switched execution. Do not enable a route until native billing, exact model,
tool, isolation, and serialized account-admission probes pass. Retain **UNKNOWN** for unexposed quota
buckets and **NO-VERDICT** for incomplete attribution. The Codex **inline survey override** remains
in force; an explore alias or model change cannot evade it.

Initial automatic limits, when verified and enabled, are one child at depth one and one admitted
scheduled execution chain per account across engineer and improver. Admission is before inference;
schedule offsets and in-session preflight do not enforce it. Reserve 20% of short-window and 15% of
weekly allowance, accounting for all attempts and unsettled consumption. These are pilot parameters,
not measured optima. A missing estimate or bucket never becomes zero.

**Helpers in the Claude subscription's runs.** A scheduled run of `agentic-engineer-claude-subscription` may give
separate tasks to `lane-helper` subagents of its own run ([definition](../agents/lane-helper.md)). They belong to
the run, like the surveyor. This is not automatic routing, which stays disabled.
The maintainer allowed this on 26 December 2026. Asked "May Claude's main agent in kagent use helpers that write code,
starting with one and later up to three at the same time?", they answered "Yes that is totally fine". It covers this one
lane, inside the subscription that already exists, and never a Fable model. OpenAI's subscription has its own rule
below. Anything beyond that is a new question.
- **What the harness enforces**, outside the run's reach (`scripts/kagent-harness/lane-helper-guard` in the platform):
  which Agent may have them (`LANE_HELPERS_AGENT`, one Agent only); how many work at once (`LANE_HELPERS`, one to
  begin with, never more than three); their model, which is the
  lane's own and never a Fable model; no shell, network or GitHub tool, so a helper cannot push, merge or claim;
  one work folder for each helper; no change after the time the Engineer set for the task; and no new helper, nor
  more work for one, three hours after the run began.
- **What the Engineer does:** it picks tasks that do not touch each other, claims each one itself, and makes the work
  folder as a worktree at `$LANE_HELPER_ROOT/<name>`. It writes the end of its claim, in seconds since 1970, to
  `$LANE_HELPER_ROOT/<name>.until`, and moves that time on only after it has renewed the claim. When the helper is
  done, it checks that the claim still holds, reads the whole change, runs the checks and pushes at once: a run that is
  cut off loses what was not pushed. Only the Engineer saves the role's memory.
- **More than one helper** only after full runs with the present number showed the worker's memory staying under
  two thirds of its limit. Each step is a reviewed change of `LANE_HELPERS`.

**Helpers in the OpenAI subscription's runs.** A scheduled run of an OpenAI Engineer on the subscription may give separate
tasks to helpers of its own run (Codex's subagents). They belong to the run, on its model and effort. This is not automatic
routing, which stays disabled. The maintainer allowed it on 29 December 2026. Asked whether OpenAI's agents may use helpers
too, up to three each like Claude's, they answered "Yes, let the OpenAI agents use helpers too". It covers the subscription
that already exists, never the API lanes or the Agent Improver. Anything beyond that is a new question.
- **What the harness enforces** (`scripts/kagent-harness/cmd/lane-state/helpers.go` in the platform): how many work at once
  (`LANE_HELPERS`, never more than three), none from a helper, and no new work for one three hours after the run began. It
  refuses a helper's usual commands that reach GitHub or another server, push, or name the role's memory. A helper has a
  shell, so this is no security boundary: it reaches nothing that its run does not reach.
- **What the Engineer does:** it picks tasks that do not touch each other, claims each one itself and makes a worktree for
  it. It reads the whole change, runs the checks and pushes. Only the Engineer claims, pushes, merges, comments and saves the
  role's memory. The portfolio survey stays inline.
- **More helpers than now** only after full runs with the present number showed a run's memory staying under two thirds of
  its limit. Each step is a reviewed change of `LANE_HELPERS`.

**The kagent subscription lanes keep no 15% weekly reserve.** The maintainer's direction of 26 December 2026 is to "ALWAYS
pace themselves to use their full week/month limits before resets, so they never let tokens go to waste". The
[cadence guide](cadence.md#the-kagent-lane-in-cluster) says how the Engineers spread the week instead. The
OpenAI one leaves only what code reviews on the same plan need. The 20% short-window reserve and every other limit
here stay as they are.

Each delegated writer requires an isolated worktree, explicit file/interface scope, enforced tool
permissions and claim fencing. The delivery owner integrates the result after checking its revision
and evidence. Registrations expire after 14 days and require fresh reviewed evidence to renew.

The instance named by `policyPublisher` in the registry is the single policy publisher, fenced by
the existing issue claim and current-head PR workflow even against overlapping runs of itself.
Other registered instances supply independent evidence and review. Weekly candidate research uses an existing improvement run, with at most a 10% canary
only after runtime admission is verified. Keep the Sol xhigh baseline until that experiment is
admitted. Use the [routing telemetry procedure](../plugin-consumption/inference-routing-telemetry.md)
and its scorecard to count complete attempt chains and accepted outcomes; never attribute a mixed
model PR to its final model. Two weeks and 30 completed tasks per arm/class are minimum floors,
not proof of statistical significance. Billing, No-Fable, ownership and quality floors are vetoes.
Changes to protected spend/model/runtime limits require explicit maintainer direction; benchmarks
may nominate aliases but cannot authorize activation or automatically select `latest`.
