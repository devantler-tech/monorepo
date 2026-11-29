# ADR 0015: Run the scheduled agent lanes in platform pods, with the host as the fallback

Status: Proposed. It becomes accepted only when the two proofs under *Conditions* hold. Read it with the
proposed amendment of 2026-11-29 at the end, which replaces decision 3.

Date: 2026-11-11

Builds on: [ADR 0014](0014-kagent-claude-api-credit-lane.md)

Issue: [#4942](https://github.com/devantler-tech/monorepo/issues/4942), under the epic
[#4853](https://github.com/devantler-tech/monorepo/issues/4853)

## Context

The Claude and Codex lanes run on the maintainer's own machine, beside his keychain, his signing
key and his personal sign-ins, and with a route to his local network. On 2026-11-04 he asked for the
agents to run in a container, a cloud runner or a runtime's own sandbox instead, with every tool and
permission they need to keep working without his help. His note on the epic adds one limit: the
platform is the preferred place, but not at the price of pay-per-token billing.

The spike [#4854](https://github.com/devantler-tech/monorepo/issues/4854) compared the options on
2026-11-11 from the vendors' public documentation and this repository. Its
[result](https://github.com/devantler-tech/monorepo/issues/4854#issuecomment-6803112763) holds the
evidence and the sources; this record keeps the decision and its reasons.

ADR 0014 already runs Claude Code on the platform in a sandboxed kagent harness, with an outbound
allow-list, short-lived GitHub App tokens added on the way out, signed commits and a pinned plugin.
That lane is paid from an API credit. The two host lanes are paid from flat-rate subscriptions and
must stay that way.

## Decision

1. **Claude lane.** It moves to a platform pod in the kagent Claude Code harness that ADR 0014
   builds, signed in with the Claude subscription instead of the API credit.
2. **Codex lane.** It moves to a platform pod of its own with an outbound allow-list, signed in with
   the ChatGPT plan. If kagent cannot host Codex, a plain scheduled pod does.
3. **The host stays the fallback.** Both host lanes keep running as they do today until the
   sandboxed runs have held up over an observation window. The maintainer sets the length of that
   window and what counts as holding up, and he decides when a host lane is retired. Until he does,
   nothing is retired.
4. **Nothing moves on this record alone.** It changes no runtime, permission, schedule, identity or
   billing route. Each lane moves through its own reviewed change after its proof.

## Conditions

The decision rests on two links nobody has tried yet. Each has its own issue:

- [#4940](https://github.com/devantler-tech/monorepo/issues/4940): a Claude run signed in with the
  subscription completes in the kagent harness, a probe shows it cannot reach the local network, and
  one run's use of cluster capacity is measured.
- [#4941](https://github.com/devantler-tech/monorepo/issues/4941): a Codex run signed in with the
  ChatGPT plan completes in a platform pod with the same probe.

If a proof fails, this record is amended before any lane moves. A failed proof never falls through
to pay-per-token billing.

## Options compared

| | Runtime's own sandbox on the host | Platform pod (chosen) | Vendor cloud sessions |
|---|---|---|---|
| Cut off from the local network | Partly. Claude's sandbox covers the shell only; MCP servers and file tools stay outside | Yes: pod network policy plus an allow-list | Yes |
| Same tools as today | Yes, except that Claude's network filter blocks SSH pushes | After the pinned tool image exists ([#4867](https://github.com/devantler-tech/monorepo/issues/4867)) | No local tools or MCP servers |
| Acts as the GitHub App ([#4601](https://github.com/devantler-tech/monorepo/issues/4601)) | No. Personal sign-ins stay within reach | Yes | No. It acts through the user's own GitHub account |
| Signed commits | With the host's signing key | Signed by the App | Not established |
| Memory, worktrees and caches | Unchanged | On a volume ([#4910](https://github.com/devantler-tech/monorepo/issues/4910)) | Lost with every run |
| Flat-rate billing kept | Yes | Yes, if the two proofs hold | Yes |
| Upkeep | Low | An image, a policy and secrets to maintain | Low |

## Reasons

- **It is the only option that ends the exposure.** A sandbox on the host still runs beside the
  maintainer's credentials and network. A pod has neither.
- **It reuses what exists.** The platform already supplies network policy, scoped secrets, volumes
  and scheduling, and ADR 0014 adds the harness and the App identity. No second mechanism is built.
- **It keeps flat-rate billing.** Both vendors document a sign-in for unattended runs that uses the
  subscription and not per-token pricing.
- **Vendor cloud sessions do not fit scheduled lanes.** Each run starts from a fresh clone, so
  private memory has no safe home, and the agent's own tools are missing.
- **Hosted CI runners** put the model credential in the job's environment, which ADR 0014 rejected.

## Risks

- **The subscription sign-in may have to sit inside the pod.** kagent adds credentials on the way
  out for an API credential. Whether it can do that for a subscription sign-in is unknown, and a
  sign-in stored in the pod is weaker than the kagent lane's design. #4940 answers it.
- **Cluster capacity is not measured.** Two lanes run about twice an hour each. If that needs more
  paid nodes, the cost is weighed against the protected-outcomes floor before any schedule moves.
- **One failure domain.** An engineer that runs only on the platform stops when the platform does,
  and it is the engineer that repairs the platform. That is why the host stays the fallback.
- **Usage limits do not change.** Moving a run does not change the subscription limits the lanes
  already reach ([#4718](https://github.com/devantler-tech/monorepo/issues/4718)).
- **A sandbox that refuses ordinary commands costs autonomy.** Any refusal the new environment
  causes is filed under [#4288](https://github.com/devantler-tech/monorepo/issues/4288).

## Consequences

- The work that has to exist before a lane can move is already tracked under
  [#4866](https://github.com/devantler-tech/monorepo/issues/4866): the tool image, loading the whole
  plugin, keeping overlapping runs from overwriting each other's memory, and letting the Agent
  Improver read transcripts produced in the cluster
  ([#4870](https://github.com/devantler-tech/monorepo/issues/4870)).
- Interactive sessions are not decided here. The epic covers them; this record covers the two
  scheduled lanes.
- Codex's own network allow-list on the host already refuses private destinations by default. It is
  a stopgap the Agent Improver may weigh, not the end state.

## Amendments

- **2026-11-29 (proposed): what the proofs have shown so far, and what changes.** Neither proof is
  complete, so this record stays Proposed. Nothing here starts a lane, changes a schedule or retires
  a host lane. The evidence is on
  [#4940](https://github.com/devantler-tech/monorepo/issues/4940) and
  [#4941](https://github.com/devantler-tech/monorepo/issues/4941).

  *What the maintainer has said since this record was written.* On 2026-11-20 (the dated additions to
  [#4853](https://github.com/devantler-tech/monorepo/issues/4853)): every scheduled workflow of both
  desktop apps migrates, no automated run keeps the Mac as a permanent fallback, and before any
  cutover the target runtime must show the latest approved model at `xhigh` effort with
  subscription-only billing. On 2026-11-29: "Remember that both Claude and ChatGPT must also run in
  kagent soon." These are newer than decision 3 and win over it:

  1. **The host is a fallback only until the sandboxed runs hold up** (replaces decision 3). After a
     verified cutover of every inventoried workflow, the host schedules are deactivated. The
     maintainer still sets the observation window and decides each retirement. The Mac stays the
     place for the maintainer's interactive sessions, and those are the recovery path when the
     platform itself is down, so the *One failure domain* risk is answered by a person and no longer
     by a second automated lane.
  2. **Claude stays on kagent's Claude Code harness, with a sign-in the harness does not offer
     itself.** kagent 1.0.1 compiles only API keys and Bedrock tokens for this harness, sets a
     placeholder `ANTHROPIC_API_KEY`, and takes only literal environment values, so no Secret can
     reach the run that way. An offline test with a dummy token and no network showed what remains
     possible: given a placeholder in `CLAUDE_CODE_OAUTH_TOKEN`, Claude Code 2.1.285 sends it as
     `Authorization: Bearer`, the header an `EgressPolicy` can replace at the gateway. When the
     placeholder API key is also set, the API key wins, so the image's existing `claude` wrapper has
     to remove it. Two guards keep a mistake from reaching API billing: the run's `ModelConfig` holds
     a value that is not a key, and its egress does not include the API-credit lane's proxy.
  3. **Effort is set explicitly.** In the same test the harness sent `medium` effort by default and
     `xhigh` only with `CLAUDE_CODE_EFFORT_LEVEL=xhigh`. A lane that does not set it fails the
     2026-11-20 gate without an error, so each canary logs the effective model and effort.
  4. **Codex gets a plain scheduled pod.** kagent has a native Codex harness (Codex CLI 0.161.0), but
     it supports API keys and Bedrock only, states that account login is not supported, and writes
     Codex's configuration itself, without an effort setting. The bring-your-own harness would mean a
     permanent adapter of our own, which the 2026-11-20 direction rules out. The pod signs in by
     device code and keeps its own sign-in on its own volume, so Codex refreshes the file in place
     and no copy of the Mac's sign-in is made. One run at a time, because the vendor allows one
     machine or one serialized stream per sign-in. "In kagent" holds for Codex only once kagent
     supports account login; until then the pod is on the platform, beside kagent.
  5. **A subscription-signed pod never receives client work.** Work from clients has its own
     decision. Which lane may take it follows from how the run is billed, not from where it runs.

  *What is weaker than the API-credit lane (ADR 0014).* That lane holds no long-lived model
  credential: a short token is exchanged from the cluster's own identity. A subscription sign-in has no
  such exchange. Claude's token lives for a year and would sit in the secret store and the gateway,
  outside the sandbox. If it cannot be added at the gateway, it sits inside the sandbox, where the
  agent can read it. Codex's sign-in sits inside the pod in either case, readable by the agent, so
  that pod's egress list and the absence of other credentials are its protection.

  *Capacity.* The API-credit lane uses the same harness and workers. Over its runs on 2026-11-29 a
  worker peaked at 1.5 CPU and about 0.6 GiB of process memory, and averaged a quarter of a CPU. It requests
  250m CPU and 512 MiB. Both lanes' normal overlap fits in the workers' free requests without a new
  node at that size. Those runs do no builds or local tests, and the sandbox's working space is
  memory inside a 4 GiB limit. A host lane builds and tests, so **the cadence question is answered
  only for work through GitHub's API**. Disk-backed working space and one measured build are needed
  before either lane can move whole.

  *Still open, and not settled by this amendment.*
  - The run signed in with the subscription, for either runtime, and what it is billed to.
  - The network probe from inside both pods. By design a kagent sandbox reaches only Substrate's
    gateway, which allows named origins and no IP addresses; that is read from the configuration and
    not yet observed.
  - The vendors' terms for unattended sign-in. They were read on 2026-11-29 and the result is with
    the maintainer. No sign-in is created before the maintainer decides, and an unclear answer is
    treated as a no.
