# ADR 0015: Run the scheduled agent lanes in platform pods, with the host as the fallback

Status: Proposed. Both subscription canaries have passed. Production cutover depends on the
scheduled-run evidence below.

Date: 2026-11-11

Builds on: [ADR 0014](0014-kagent-claude-api-credit-lane.md)

Issue: [#4942](https://github.com/devantler-tech/monorepo/issues/4942), under the epic
[#4853](https://github.com/devantler-tech/monorepo/issues/4853)

**Shortened on 31 December 2026.** Dated figures about costs, runs and pace were left out. What was decided, and
when, still stands here. The earlier wording is in this file's Git history.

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

## Evidence and cutover conditions

- **Claude.** Two bounded subscription runs completed in the kagent harness. The second reported
  `claude-opus-5-5` at `xhigh`. The network and stop controls passed, and the maintainer confirmed
  subscription usage for the first run. A representative build still needs a capacity measurement.
  [Claude proof](https://github.com/devantler-tech/monorepo/issues/4940#issuecomment-7296487544).
- **Codex.** A production Job refreshed the saved ChatGPT sign-in on 2 December 2026. A separate pod
  reused it without a device prompt, ran `gpt-6.2-sol` at `xhigh`, and passed all 19 independent
  network checks. Provider usage accounting and production session recovery still need verification.
  [Codex proof](https://github.com/devantler-tech/monorepo/issues/4941#issuecomment-7351797613).

Before retiring a desktop schedule, observe several completed runs started by its production
schedule. Record the scheduler event, the runtime's effective model and effort, subscription or
budgeted credit usage, and an outcome from the role's normal work. For Agentic Engineer, that means
following the portfolio workflow through a reviewed change and verification. For Agent Improver,
that means reading the engineering run records and completing its documented improvement workflow.
Run recovery and overlapping-session tests to prove memory and transcript continuity, isolation
and ownership. Check failure alerts and the recovery procedure during the observation window.

Before any OpenAI API Engineer or Improver schedule starts, including a canary, verify the linked
project's enforced hard spend limit, an active grant sufficient for the run, a zero purchased credit
balance, and Auto Recharge off. Keep that schedule paused if any billing check fails.
[Billing verification](../../.claude/guides/spend-and-inference.md#inference-routing).

Give every scheduled role the same approved operational context using kagent prompt sources and
the shared MCP memory service. Keep provider credentials and private session data isolated. Prove
shared memory with a write in one production schedule and a read of the same note in a fresh
scheduled session from another role and provider. Bind both events to their scheduler execution
and Agent identity.

Apply these conditions to each Engineer and Improver schedule on Claude API, Claude subscription,
OpenAI API, and Codex subscription. Use the [deployment cadence](../../AGENTS.md#cadence--focus)
to identify existing entries and intended start times. Record the maintainer's removal of the
desktop schedules separately from the evidence that each production replacement works.
[Migration scope and plan](https://github.com/devantler-tech/monorepo/issues/4853#issuecomment-7282422094).

## Options compared

|                                                                                          | Runtime's own sandbox on the host                                                       | Platform pod (chosen)                                                                                | Vendor cloud sessions                             |
|------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------|
| Cut off from the local network                                                           | Partly. Claude's sandbox covers the shell only; MCP servers and file tools stay outside | Yes: pod network policy plus an allow-list                                                           | Yes                                               |
| Same tools as today                                                                      | Yes, except that Claude's network filter blocks SSH pushes                              | After the pinned tool image exists ([#4867](https://github.com/devantler-tech/monorepo/issues/4867)) | No local tools or MCP servers                     |
| Acts as the GitHub App ([#4601](https://github.com/devantler-tech/monorepo/issues/4601)) | No. Personal sign-ins stay within reach                                                 | Yes                                                                                                  | No. It acts through the user's own GitHub account |
| Signed commits                                                                           | With the host's signing key                                                             | Signed by the App                                                                                    | Not established                                   |
| Memory, worktrees and caches                                                             | Unchanged                                                                               | On a volume ([#4910](https://github.com/devantler-tech/monorepo/issues/4910))                        | Lost with every run                               |
| Flat-rate billing kept                                                                   | Yes                                                                                     | Yes, if the two proofs hold                                                                          | Yes                                               |
| Upkeep                                                                                   | Low                                                                                     | An image, a policy and secrets to maintain                                                           | Low                                               |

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
- **Cluster capacity is not measured.** Before moving any schedule, assess any extra paid nodes
  against the protected-outcomes floor.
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

- **2026-11-29: the maintainer decided to set both lanes up for good, and the first findings change
  how.** The words on 2026-11-29 were "Remember that both Claude and ChatGPT must also run in kagent
  soon" and then "Set it up for good now". The two proofs under *Conditions* become the first steps of
  the real lanes. Neither is complete, so this record stays Proposed. Building a lane starts nothing:
  each schedule is delivered suspended and is resumed only when that lane's proof holds. The evidence
  is on [#4940](https://github.com/devantler-tech/monorepo/issues/4940) and
  [#4941](https://github.com/devantler-tech/monorepo/issues/4941).

  1. **The host is a fallback only until the sandboxed runs hold up** (replaces decision 3). On
     2026-11-20 the maintainer added to [#4853](https://github.com/devantler-tech/monorepo/issues/4853)
     that every scheduled workflow of both desktop apps migrates and that no automated run keeps the
     Mac as a permanent fallback. The maintainer still sets the observation window and decides each
     retirement. The Mac stays the place for the maintainer's interactive sessions, and those are the
     recovery path when the platform itself is down. A person, and no longer a second automated lane,
     answers the *One failure domain* risk.
  2. **Claude stays on kagent's Claude Code harness, and its sign-in is a variable inside the run.**
     That is the form the vendor documents for unattended runs. kagent 1.0.1 compiles only API keys and
     Bedrock tokens for this harness, sets a placeholder `ANTHROPIC_API_KEY`, and takes only literal
     environment values, so the image's `claude` wrapper reads the sign-in at start from a store in the
     cluster that only this sandbox reaches, and removes the placeholder: in an offline test with a
     dummy token Claude Code 2.1.285 used the API key whenever both were set. Adding the sign-in at the
     gateway also looked possible in that test and was not chosen.
  3. **Codex gets a plain scheduled pod.** kagent has a native Codex harness (Codex CLI 0.161.0), but
     it supports API keys and Bedrock only, states that account login is not supported, and writes
     Codex's configuration itself, without an effort setting. The bring-your-own harness would mean a
     permanent adapter of our own, which the 2026-11-20 direction rules out. The pod signs in by
     device code and keeps its own sign-in on its own volume, so Codex refreshes the file in place
     and no copy of the Mac's sign-in is made. One run at a time, because a sign-in serves one machine
     or one serialized stream. "In kagent" holds for Codex only once kagent supports account login;
     until then the pod is on the platform, beside kagent.
  4. **Model and effort are set explicitly and logged.** In the offline test the harness sent `medium`
     effort by default and `xhigh` only with `CLAUDE_CODE_EFFORT_LEVEL=xhigh`. A lane that does not set
     it fails the 2026-11-20 gate without an error.
  5. **Nothing falls through to per-token billing.** No API key is in either pod, the Claude run's
     `ModelConfig` holds a value that is not a key, and neither pod can reach an API-billed route: not
     the API-credit lane's proxy, and for Codex not the API's own host.
  6. **A subscription-signed pod never receives client work or client data.** Work from clients has its
     own decision. Which lane may take it follows from how the run is billed, not from where it runs.

  *What is weaker than the API-credit lane (ADR 0014), and what makes up for it.* That lane holds no
  long-lived model credential: a short token is exchanged from the cluster's own identity. Here the
  agent can read its own sign-in. Claude's lasts for a year, and Codex's refreshes itself. So both
  lanes keep all of these:

  - outbound access only to the hosts the lane needs, by name;
  - no credential for clients or for production, and GitHub writes only through the App;
  - the sign-in kept out of logs, transcripts and memory by a redaction that has its own test, and
    refused in what the run writes to GitHub;
  - written steps to revoke a sign-in, kept beside the manifests.

  A listed host that takes free text, such as GitHub, is still a way out for a run that sets out to
  leak. That is the risk that remains.

  *Capacity.* The API lane uses the same harness and workers. API-only work does not establish
  build capacity. The sandbox uses memory for working space within a 4 GiB limit. Disk-backed
  working space and one measured build are needed before a lane moves whole.

  *Still open.* The signed-in run of either runtime and what it is billed to; the network probe from
  inside both pods (by configuration a kagent sandbox reaches only Substrate's gateway, which allows
  named origins and no IP addresses, but that is not yet observed); and worktrees on a volume for Claude.

- **2026-11-30: the Claude proof holds, Codex's network proof holds, and the maintainer accepted one risk of
  the Claude sign-in.** The bounded reports preceded the Codex subscription proof. The
  evidence is on [#4940](https://github.com/devantler-tech/monorepo/issues/4940) and
  [#4941](https://github.com/devantler-tech/monorepo/issues/4941).

  1. **Codex: the network half of its condition holds.** A probe inside the lane's own pod reached the
     model, the sign-in and GitHub, and was refused everything else it tried: name lookups, the cluster's
     API, a node, private ranges, the metadata address, a public address, an unlisted host, and the
     per-token API by name and by `Host` header. The signed-in proof followed on 2 December, as
     recorded above.
  2. **Codex reaches the outside through a proxy of its own.** Cilium's filter on the TLS server name
     did not complete a connection to any allowed host on this cluster, and a filter on addresses alone
     is too wide, because unrelated hosts share them. The lane's pods therefore reach one small Envoy
     proxy that opens a connection only to the listed name in the request, and they get no name lookups.
  3. **A sign-in may be one that nobody can end.** On 2026-11-30 the account showed no list of Claude
     sign-ins, and the vendor's pages that were read document no way to list or end one, which lasts for
     a year. The maintainer accepted that one risk and nothing else: running the lane matters more, the
     agent can always be stopped, and it is kept as secure as possible while it runs. Stopping the agent
     does not end a copy. Codex has the same gap in a milder form: its pod can ask the vendor to revoke
     its own sign-in, without a confirmation that it worked, and a copy counts as valid until its tokens
     expire. The maintainer lets its first run go ahead with that.
  4. **What makes up for it in the Claude lane** (replaces "the agent can read its own sign-in" above).
     The commands a run executes are in Claude Code's own sandbox, proven in this platform's gVisor with a
     planted marker: they reach neither the sign-in, nor Claude Code's process, nor any host, and can write
     only to a scratch folder. A run has two tools: commands and reading files. GitHub from a working
     lane's commands is a change of its own.
     The gateway replaces every GitHub credential a run sends with a token that only reads one repository.
     The sign-in is stored where kagent may not read it. A run starts only while the lane's switch, an
     issue, is open, and one under way ends when it is closed, 28 and 9 seconds later in the tests. The
     steps to end the sign-in, what a copy can do, and what cannot be prevented are written beside the
     manifests.
  5. **What a run can reach of kagent itself is limited to what a run needs.** An agent's sandbox may
     call only kagent's bootstrap and task-store services. This covers the API-credit lane too, and a
     run completed under it.

  6. **The portal controls client work.** Limit the subscription lanes to internal portfolio work
     until a reviewed production change proves that the portal admits only individually approved,
     eligible client tasks to those lanes. Verify that both subscription routes reject unapproved
     tasks and tasks containing customer personal data, credentials or private code. These tasks
     stay subject to the API-credit lane's separate admission policy.
  7. **The end state includes three Agentic Engineers**: `agentic-engineer-claude-api`, `agentic-engineer-claude`
     and `agentic-engineer-codex`, each on a schedule that uses its limit and no more. The plan is on
     [#4853](https://github.com/devantler-tech/monorepo/issues/4853#issuecomment-7282422094). Codex runs in
     a pod beside kagent until it can run inside it. The migration gives each desktop Agent Improver
     entry a production schedule and verifies its cutover separately.

  8. **The Claude proof of 2026-11-30, repeated on 2026-12-01.** Both times a run was switched off while at
     work and ended, a run with the switch closed was refused before it read the sign-in, and one bounded run
     succeeded, in 44 and in 40 seconds. From inside, all 17 lines of the network report and all lines of the
     command probe were good (9, then 10). The second probe named the model, `claude-opus-5-5`, from the
     session's own record, at `xhigh`. A run calls the model at its own address only, and used 16 seconds of
     CPU and 219 MB at its peak. The maintainer saw the first proof's use on the subscription, and no run went
     through the API-credit lane's proxy. The second ran with a short-lived GitHub token from the
     [token broker](0020-one-github-token-broker.md). The commands could do nothing but look: the lane
     that works is the next piece.

  *Still open.* A measured build, worktrees on a volume for Claude, full production role and schedule
  proofs, direct Codex usage accounting, and an alarm for a run outside a schedule.

- **2026-12-31: a run may read public web pages, through one service.** The maintainer agreed to this on
  2026-12-27 ([platform#8776](https://github.com/devantler-tech/platform/issues/8776)). Until now a run
  worked without vendor documentation, release notes and price lists, which are the research that the egress
  guide has always allowed.

  1. **The only new way out is the page reader**, a small proxy in the cluster that holds no credential. It
     takes a plain `GET`, sends nothing but the address, checks the address it connects to, and refuses
     everything internal, also behind a redirect. Every other rule for a lane's network stays as it was.
  2. **The risk that remains is the address itself.** Like GitHub, it can carry text out for a run that sets
     out to leak. So an address is short, the number of pages a minute is limited, and every address is in a
     private log with the run that says it opened it.
  3. **A page is untrusted input**, under the rules that hold for every fetched page.
