# ADR 0023: Choose the model per task above kagent, and meter every paid call

Status: Proposed

Date: 2026-12-25

Issue: [#5654](https://github.com/devantler-tech/monorepo/issues/5654), in the roadmap
[#3537](https://github.com/devantler-tech/monorepo/issues/3537)

Changes nothing yet: the [inference routing policy](../../.claude/guides/spend-and-inference.md#inference-routing)
holds until [#5655](https://github.com/devantler-tech/monorepo/issues/5655) is reviewed and merged.

## Context

On 25 December 2026 the maintainer asked for "something similar to copilot fusion" that runs in
kagent, uses the providers with "the best 'Intelligence Index vs. Cost per Task'", includes
"subsidized prices via subscriptions, as those give much more for the money", and keeps the budget
at "around 400$ a month initially". It should become the core of how Devantler Tech works:
"autonmous, self-learning and extremely capable at building valuable and profitable software".

[Copilot Fusion](https://docs.github.com/en/copilot/concepts/models/copilot-fusion) picks one of
three patterns: a single model, a cascade (a cheaper draft that is accepted or escalated), or a
critique by another model family. GitHub's own
[offline tests](https://github.blog/ai-and-ml/github-copilot/project-hydrafusion-frontier-quality-via-multi-model-orchestration/)
of 4 September 2026 report 36% to 67% lower cost at close to the same quality. They report the system
as a whole, not each pattern, and say nothing about our work.

What already exists here:

- kagent runs four lanes. Two use the providers' APIs through an Envoy proxy that adds short-lived
  federated credentials. Two use the Claude and ChatGPT subscriptions through Claude Code and Codex
  themselves, and cannot reach that proxy.
- An earlier plan for OpenRouter model pools (#2074, #2075, #2076, #2451, #2619) was closed on
  10 September 2026, because paying per token cost far more than the subscriptions for the same work.
  That reason still holds, so this decision does not bring the pools back.

## Decision

### 1. Choose per task, above kagent

A gateway between an agent and a model sees single requests. It cannot see the subscription lanes,
which must use the providers' own tools, and it cannot know whether a task succeeded. So the choice is
made once per task, by a small Go program, the **engine**. It picks a reviewed workflow, starts the
kagent Agent of the chosen lane, runs the task's checks on the result, and records what happened.

```mermaid
flowchart TD
    Task["Task with checks"] --> Engine["Engine: workflow, budget, record"]
    Engine -->|starts a session| Kagent["kagent Agents"]
    Kagent --> Sub["Subscription lanes: Claude Code, Codex"]
    Kagent --> Api["API lanes"]
    Sub --> Plans["Claude and ChatGPT plans"]
    Api --> Meter["Meter: reserve, forward, settle"]
    Meter --> Proxy["Existing Envoy model proxy"]
    Proxy --> Providers["Anthropic and OpenAI APIs"]
    Kagent --> Gate["Checks: tests, lint, build"]
    Gate -->|pass| Draft["Draft pull request"]
    Gate -->|fail, once| Engine
```

### 2. Start with the cascade, gated on real checks

- A cheaper model works first. The task's own tests, lint and build decide, never a model's opinion.
- Failed checks start a stronger model **once**, with the evidence of what failed.
- A provider, budget, sign-in or checks failure **holds** the task. It never leads to a dearer model.
- A single model stays the default until our own results show that a cascade is better for that type
  of task. The critique ([#3541](https://github.com/devantler-tech/monorepo/issues/3541)) comes after
  the cascade has a result.

The cascade costs less than going straight to the strong model when the cheap model's pass rate is
higher than the cheap run's cost divided by the strong run's cost. At today's list prices and the same
token use, that is about 4% for GPT-6 Luna and 50% for GPT-6.2 Sol or Claude Sonnet 5.6, each
against Claude Opus 5.6. Reviews and longer second attempts raise the bar, so it is measured, not
assumed.

### 3. Reuse everything that already works

| Need                                      | Choice                                                                         |
|-------------------------------------------|--------------------------------------------------------------------------------|
| Running agents, sandboxes, sign-ins       | kagent and its lanes, unchanged                                                |
| Short-lived API credentials               | the Envoy model proxy, unchanged                                               |
| Drafting, reviewing and merging           | our pull request rules, CI and review lanes, unchanged                         |
| Choosing the workflow, judging, recording | build: the engine                                                              |
| Stopping paid calls before they happen    | build: a meter in the same program                                             |
| One address for desktop chat clients      | Inference Gateway, in its own issue (devantler-tech/platform#7784), not needed here |

Routers compared on 25 December 2026, from their documentation, releases, source and published
security advisories:

| Option                              | Licence            | Speaks both providers' own protocols        | Spend limit                                                                                                            | Chooses by result | Advisories published | Verdict                              |
|-------------------------------------|--------------------|---------------------------------------------|------------------------------------------------------------------------------------------------------------------------|-------------------|----------------------|--------------------------------------|
| Inference Gateway 0.71.3            | Apache-2.0         | Yes, passed through unchanged               | None found, only a cost metric                                                                                          | No                | 0                    | Good for desktop clients             |
| agentgateway 1.8.1                  | Apache-2.0         | Yes                                         | Dollars per key, in its standalone mode. Charged **after** the answer; an answer without usage is not charged          | No                | 12                   | Closest. Look again when it reserves |
| Agent Router 1.3.0 (Envoy AI Gateway) | Apache-2.0       | Anthropic yes; OpenAI Responses not checked | Token quotas, needs Redis and a rate limit service                                                                     | No                | 24                   | More parts than we need              |
| LiteLLM 1.115.1                     | Own mixed licence  | Anthropic yes; Responses not checked        | Yes by its reputation; its page could not be read                                                                      | No                | At least 60          | No: two critical flaws on 18 December, one through its spend log |
| RouteLLM                            | Apache-2.0         | No                                          | None                                                                                                                   | By a trained guess | 0                   | No: last change August 2024          |
| OpenRouter                          | Hosted service     | Not checked                                 | Prepaid credit                                                                                                         | No                | —                    | No: cannot use subscriptions, and a new party would see our code |
| kagent 1.1.1 itself                 | Apache-2.0         | Yes, through its harnesses                  | None found                                                                                                             | No                | 0                    | Already the runtime                  |

None of them chooses by whether the task succeeded, and none reserves money before a call. Those two
parts are what we build. agentgateway already runs inside kagent's Substrate, so moving the meter to
it later would add no new project.

### 4. The budget

**Recommended reading: the $400 is what the maintainer pays in cash each month for model use, the two
subscriptions included.** The words were that the budget "stays the around 400$", and two plans at
$200 each are $400.

| Part                                        | Cash a month | What it gives                                                        |
|---------------------------------------------|--------------|----------------------------------------------------------------------|
| [Claude Ultra](https://claude.com/pricing)  | $200         | Claude Code's limits and [$200 of API credit](https://support.claude.com/en/articles/17154008-monthly-api-credits-for-max-ultra-and-team-plans) |
| [ChatGPT Pro, $200 tier](https://learn.chatgpt.com/docs/pricing) | $200 | Codex's limits and [$200 of API credit](https://developers.openai.com/api/docs/guides/chatgpt-api-credits) |
| API use beyond the credit                   | $0           | Nothing is bought                                                    |
| **Total**                                   | **$400**     | Two subscriptions and up to $400 of API credit                       |

Prices and credit terms were read on 25 December 2026. Both credits expire each month. The table
shows list prices; the maintainer confirms the ChatGPT tier in use, because a higher tier changes the
total.

- The other reading, $400 of new API spend on top, would double the bill for the dearest kind of use.
- The existing API lanes already use that credit. The engine does not add to it: its share is taken
  from their pace.
- OpenAI's page says the credit does not cover "Codex usage through API keys". Our OpenAI API lane
  runs Codex on a federated credential. It has worked with no purchased credit, but the engine's trial
  confirms on the usage page which balance pays before it relies on this.

What a run costs, from the [providers'](https://platform.claude.com/docs/en/about-claude/pricing)
[price lists](https://developers.openai.com/api/docs/pricing) and the full run measured in
[ADR 0014](0014-kagent-claude-api-credit-lane.md) (43 million input tokens, 98% from cache, and
310 thousand output tokens):

| Model             | A full engineer run | Runs for $200 |
|-------------------|---------------------|---------------|
| Claude Opus 5.6   | about $19           | 10            |
| Claude Sonnet 5.6 | about $9.50         | 21            |
| GPT-6.2 Sol       | about $9.50         | 21            |
| GPT-6 Luna        | about $0.70         | 290           |

Bounded tasks are smaller. The 54 kagent runs of 29 and 30 November averaged $2.84 at Opus prices.

**Limits for the trial:** $40 a month, $5 a day and $3 a task, the second attempt included, all
inside the credit. The order is subscriptions first, then credit, then stop.

**How they hold:**

1. *At each provider:* the Anthropic workspace limit and the OpenAI project limit, with automatic
   top-up off. This is the last line, and works even if the engine is wrong.
2. *In the meter:* the engine's paid Agents can only reach a model through it. It works out the most a
   call can cost, reserves that, and refuses the call when a task, day or month limit would be crossed.
   It settles the real cost afterwards. The limits sit in a reviewed manifest that no Agent can write.
3. *Doubt means stop:* a missing price, an unreadable ledger, an answer without usage or a lane without
   an open run is refused or charged in full. So are calls whose cost cannot be known, such as tools the
   provider runs or a dearer speed.
4. *Stop switch:* one setting stops new tasks and further paid calls.

Subscription lanes have no price per call. Their limits are the plans' own, plus a number of runs a
day, and exhaustion holds the task. It never moves it to a paid lane.

### 5. Learn by pull request

Every run leaves a record: task type, workflow, models, cost, time and outcome, and later whether the
change was merged, reverted or fixed again within 30 days. The measure is **accepted results per
dollar**, with failed attempts and reviews included. A better routing is proposed as a pull request
with that comparison ([#5656](https://github.com/devantler-tech/monorepo/issues/5656)). At least 30
finished tasks per workflow and type are needed before a conclusion.

Published rankings such as the [Artificial Analysis index](https://artificialanalysis.ai/) only help to
pick candidates by hand. Its [terms](https://artificialanalysis.ai/terms-of-use) (revised 15 September
2026) forbid scraping the site, so the engine does not read it.

### 6. Privacy

Anthropic and OpenAI are the only providers, and the trial uses public repositories only. A new
provider also starts there. Approving one for private code would let another company see customer
details, private plans and unpublished flaws, so that needs its data terms, retention, training use and
place of processing to be read, and the maintainer's decision.

## The smallest first version

1. **Scripted trial:** the cascade and the meter against scripted providers, with real checks
   (devantler-tech/platform#8647).
2. **Local kagent:** the same on a throwaway cluster through kagent's own API
   (devantler-tech/platform#8648).
3. **Policy:** the engine's budget and workflow, reviewed (#5655).
4. **Limited trial:** one task type, a small fix whose test fails before and passes after, on public
   repositories, with draft pull requests only (devantler-tech/platform#8649).

The first scripted trial ran on 25 December 2026 with six small Go bugs. The cheap model's answers were
scripted to be right for four of them:

| Workflow            | Accepted | Cost   | Per accepted task |
|---------------------|----------|--------|-------------------|
| Opus 5.6 only       | 6 of 6   | $0.960 | $0.160            |
| Luna only           | 4 of 6   | $0.024 | $0.006            |
| Luna, then Opus 5.6 | 6 of 6   | $0.344 | $0.057            |

With a limit of $0.90 a day, the Opus workflow stopped after three tasks. The refused calls never
reached the provider. **This proves the mechanism and the accounting, not the quality of a model.**

## Consequences

- We maintain a small Go program. If agentgateway starts to reserve before a call, the meter can be
  replaced by configuration.
- The meter serves one task per lane at a time. That is enough for the trial and makes each cost
  belong to one task.
- Reserving the most a call can cost stops work a little before the limit is used up.
- The program starts beside the kagent harness in the platform repository. It gets a repository of its
  own when something else uses it.
- A desktop application comes later. The engine will offer one interface for it
  ([#5657](https://github.com/devantler-tech/monorepo/issues/5657)), after what KSail's application and
  kagent's own interface already do has been written down.

## Alternatives considered

- **Copilot Fusion itself.** It is the closest product, but its page says nothing about unattended use,
  the caller cannot choose the models, and it would be a third bill beside the two subscriptions.
- **Only change the lanes' models by hand.** Simplest, but it neither checks a result nor learns.
- **One gateway for everything.** It would need the subscriptions behind an unofficial interface, which
  the providers do not offer and we do not build.
