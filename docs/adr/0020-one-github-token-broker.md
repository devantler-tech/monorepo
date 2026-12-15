# ADR 0020: One GitHub token broker for every caller

Status: Accepted. The maintainer delegated the design on 2026-11-24, and on 2026-11-25 chose one
broker and the botantler Apps for every caller, behind a caller gate. Later that day he limited the
brokers to his own systems, set work outside his organization apart on a broker of its own, and
made the two botantler Apps interchangeable. On 2026-11-28 he chose a public issuer for the
platform's workloads, and confirmed one pool of Apps.

Date: 2026-11-24. Amended 2026-11-25, 2026-11-28 and 2026-11-29.

Issue: the epic [#5166](https://github.com/devantler-tech/monorepo/issues/5166)

## Context

Automation reaches GitHub through GitHub Apps. Today each caller mints its own tokens from App
credentials it holds itself:
- the organization's workflows use botantler-1 and botantler-2;
- the platform's agents use the devantler-tech-engineering App;
- Crossplane's GitHub provider uses an App of its own.

So the credentials are spread across many callers, each one can mint more than its job needs, and no
single place shows who may obtain which access. Most workflow callers are `devantler-tech/.github`'s
shared workflows.

On 2026-11-24 the maintainer asked for one hosted service to handle all programmatic GitHub access:
workflows and platform workloads prove who they are with workload identity instead of stored
credentials, only the service's own App credentials live in OpenBao, and the service spreads load
over both botantler Apps, because GitHub rate-limits each App installation separately. He asked
whether hosting it on the platform creates a chicken-and-egg problem.

On 2026-11-25 he set the boundary: only devantler-tech repositories, devantler-tech workloads and
named customer repositories may ever get a token from his Apps. He chose one broker, with
botantler-1 and botantler-2 as the Apps for every caller, and asked for protection against floods.

Later on 2026-11-25 he added two points:
- A token for a repository outside his organization needs a public GitHub App, because only a public
  App can be installed by other accounts. So internal and external work need separate brokers. Both
  may be public, behind Envoy gates.
- Only his own systems may request tokens, on both brokers. The brokers are part of his offering,
  not a service others can rely on to reach his customers or his systems. This replaces named
  customer repositories as callers.

He then asked that every policy be able to mint from either botantler App. He accepted that this lets
any token with `contents: write` create a release tag.

On 2026-11-28 he chose how platform workloads prove who they are. The earlier plan let the broker read
the service-account issuer's documents from the API server without authentication. The live cluster
showed what that needs:
- The issuer is the API server's IP address, so it changes with a rebuild and nothing outside the
  cluster can use it.
- Anonymous access is off. Allowing it on two paths only takes an authentication config file, which
  Kubernetes refuses beside the `--oidc-*` flags the maintainer's Dex login uses.

He also confirmed one pool of Apps for every caller, Crossplane included: fewer Apps to maintain, and
each token still carries only what its reviewed policy grants.

## Decision

1. **[octo-sts](https://github.com/octo-sts/app) is the broker.** A caller presents an OIDC token. The
   broker checks it against a trust policy and returns an installation token scoped to that policy's
   repositories and permissions. It lasts at most an hour, and the caller revokes it when done.
   - GitHub Actions callers use `octo-sts/action` with `id-token: write`. The issuer is
     `https://token.actions.githubusercontent.com`.
   - Platform workloads present a projected service-account token, whose issuer is the cluster's
     public issuer (decision 10).
   - The broker accepts those two issuers only (`OCTOSTS_ALLOWED_ISSUERS`).
2. **A caller gate admits only allowed callers, before octo-sts sees the request.** Any GitHub
   repository in the world can get an Actions token for the broker's audience. octo-sts reads a
   trust policy from GitHub before it checks the caller, so without a gate anyone could spend the
   Apps' shared hourly quota on made-up identities. A loose policy in any devantler-tech repository
   would also admit them. octo-sts has no caller allowlist, so an Envoy in the broker's pod takes every
   request:
   - It verifies the token against GitHub's published keys or the cluster's pinned one (decision 10),
     and requires the broker's audience and an expiry.
   - It admits only these callers:
     - a GitHub Actions token from the devantler-tech organization, matched by its numeric ID
       (`repository_owner_id`), which survives renames and cannot be re-registered;
     - a named platform workload, by its exact service-account subject.
   - It gives admitted callers a per-pod request budget.
   - It forwards only the exchange endpoint, with the token, so octo-sts still verifies it and
     applies the trust policy.

   The allowlist lives in the platform repository, and a test pins it, so it changes only on purpose.
   The gate goes if octo-sts gains an equivalent.
3. **Every grant is a file reviewed in a pull request.**
   - A policy lives at `.github/chainguard/<identity>.sts.yaml` in the repository the token is for,
     or in `devantler-tech/.github` for an identity that spans repositories.
   - It matches exact claims (repository, ref, workflow file, service account), never broad
     patterns. It pins its callers by the same IDs the gate uses. A required check from
     `devantler-tech/.github` enforces that on every repository.
   - A repository issues one of two OIDC subject forms, set by its `use_immutable_subject` setting:
     `repo:devantler-tech/<name>:…`, or `repo:devantler-tech@<owner ID>/<name>@<repository ID>:…`.
     A policy for one repository names the form that repository issues. A pattern that spans
     repositories admits both.
   - When octo-sts can refuse repository-level policies
     ([octo-sts/app#1919](https://github.com/octo-sts/app/pull/1919)), every grant moves to
     `devantler-tech/.github`.
4. **botantler-1 and botantler-2 serve every caller, interchangeably.** The broker routes each
   exchange to the App with more rate limit left, so a policy names no App, with the two
   exceptions under **Pins**. The agents' App and Crossplane's App retire once their callers move.
   - **Release tags:** both Apps may create them (the release-tag ruleset's bypass). So any token
     with `contents: write`, from any policy, can cut a release. The maintainer chose that for one
     pool of Apps that every caller can draw on.
   - **Pins:** a policy pins one App, listed in the required policy check, in exactly two cases:
     - **A permission only one App holds.** None does today: botantler-2 gained custom properties
       on 2026-11-25, so both Apps hold the same permissions and no policy pins an App.
     - **Writing check runs, even when both Apps hold the permission.** Only the App that created a
       check run can update it. octo-sts keeps an unpinned exchange on one App only with a sticky
       store, which this deployment does not run. Neither App holds the checks permission today.
   - **Administration:** the permission Crossplane needs is allowed in Crossplane's policy only.
5. **Only the maintainer's systems request tokens.** Customers never call either broker, not even
   for their own repositories, and work for them runs from his systems. The broker serves the
   devantler-tech organization only, so every token it mints is for a devantler-tech repository.
6. **Work in another account's repositories uses a separate external broker.** botantler-1 and
   botantler-2 stay private Apps, installed on devantler-tech only, so the broker above cannot
   mint a token outside the organization, however a policy or route is written. When work outside
   the organization first needs a token:
   - It gets a public App of its own, with the fewest permissions that work needs. The customer
     installs it on the repositories in scope.
   - A second octo-sts serves it, with its own pod, caller gate, host and App credentials. It
     shares nothing with the internal broker but the platform.
   - Its gate admits exactly the internal gate's callers, so an account that installs the public
     App gains no way to request a token.
   - Its gate also refuses an exchange whose scope is not a named customer account. The list lives
     in the platform repository and a test pins it, so an installation by anyone else is never used.
   - The trust policy lives in the customer's account, because octo-sts reads it from the token's
     target. A grant for one repository lives in that repository. An organization-wide grant lives
     in the customer's `.github` repository and can reach every repository the App is installed
     on. Either way, the customer reviews every grant in their own repository.
7. **The brokers run on the platform.** They run in prod only, because they are third-party apps
   ([ADR 0016](0016-dev-and-prod-deployments.md)), behind the public Gateway and Cloudflare. The
   App credentials live only in OpenBao and reach each broker through External Secrets.
8. **The platform's own recovery never depends on a broker.**
   - Flux pulls every source anonymously from public registries.
   - The platform deploys with each workflow's own built-in token.
   - A check keeps the platform's deploy and recovery workflows off the brokers.
   - Break-glass needs no service: an organization admin can cut a release by hand (the release-tag
     ruleset's admin bypass), and the App private keys are also kept offline by the maintainer.
9. **The organization App secrets are deleted** once nothing reads them.
10. **The cluster has its own public token issuer,** `https://oidc.platform.devantler.tech`.
    - The API server signs service-account tokens under that name. It moves there in order, and each
      step is verified before the next:
      1. The API server accepts the new issuer, and still signs with the former one.
      2. Everyone outside the cluster who trusts the former issuer is ready for the new one: the API
         server's own list does not change what they accept. Today that is the Anthropic federation.
         Each of its exchanges names one rule, and a rule binds one issuer, so a second issuer beside
         the first would not be used. Its keys are registered inline, so it only compares the issuer's
         name, and the maintainer changes that name right after step 3, keeping the rule and the keys.
         Ready means they have confirmed before step 3 that the Console allows it; if it does not, a
         second issuer and rule are added and used instead. The gap is bounded: the lane's proxy
         exchanges each identity token once, when the kubelet rotates it (about every 24 minutes), and an
         access token lasts an hour. So no exchange fails if the name changes before the first rotation
         after step 3 starts. If it changes later but within 20 minutes of that start, at most one
         exchange fails and the access token before it outlasts the next one. Nothing else uses the
         federation, and the lane ran once a day when this was decided.
      3. The API server signs with the new issuer, and still accepts the former one. The same change
         sets `--service-account-jwks-uri` to `https://oidc.platform.devantler.tech/openid/v1/jwks`.
         Without it, the discovery document would give the API server's own address for the keys. The
         broker could not read them there: anonymous access is off, and that address serves the cluster's
         own certificate authority, which nothing outside the cluster trusts.
      4. The former issuer is dropped, from the API server and from those parties, once no token and no
         party needs it. The cluster's own pods count, its network agents first. In the local test
         (Talos v1.13.12, Kubernetes v1.36.4) kube-proxy still held a former-issuer token when the issuer
         was dropped. The API server refused it, and pods lost the API server through its Service until
         kube-proxy had a fresh token. Production runs Cilium, which that test did not cover. So the drop
         waits until every pod is proven to have renewed its token, and is not needed for any caller to
         move: keeping the former issuer accepted costs nothing.
    - The API audience stays as it is, set explicitly (`--api-audiences`, which Talos sets to the API
      server's address). Left unset, it would follow the new issuer, and the API server would reject
      tokens already issued for the former audience until their holders renewed them. The local test
      covers such a token across the switch.
    - A small proxy on the platform publishes the issuer's two public documents, its discovery document
      and its signing keys, and nothing else. It reads them from the API server with its own service
      account. Anonymous access to the API server stays off, and the Dex login is unchanged. The proxy
      is deployed with no way to reach it, and gets its public route only after step 3, once its
      document is verified to name the public issuer and the public keys address. Until then it names
      the former issuer and the API server's own address for the keys, so no outside verifier could use
      it.
    - Steps 1, 3 and 4 restart the API servers. They wait until KSail restarts them one at a time
      (devantler-tech/ksail#8633). Today it restarts all of a cluster's API servers together, measured
      at about 38 seconds without any of them (three control planes, 2026-11-29). In production that
      outage has stopped the gateway from applying route changes.
    - The broker treats this issuer as it treats GitHub Actions': a fixed public address, verified over
      public TLS. It keeps refusing private addresses.
    - The gate does not fetch this issuer's keys (amended 2026-11-29, after an independent review). It
      holds the cluster's public key itself, as reviewed configuration. So whoever could change what the
      issuer's address serves could not forge a token for the gate, and a hanging fetch cannot hold up
      GitHub's callers. The price is one reviewed change of the gate when the cluster's signing key
      changes, and after a leak the pinned key is replaced before anything else.
    - The gate admits only exact `system:serviceaccount:<namespace>:<name>` subjects, with the broker's
      audience, and only tokens with at most about an hour left: no offline check can see that a token's
      workload is gone. A workload's policy names the same subject.
    - The gate admits a request only when its one credential is the token the gate verified, so octo-sts
      can act on no other.
    - Each workload has its own refresher. It exchanges that workload's short-lived identity token and
      writes one Secret, so no component holds more than one workload's identity.
    - Other parties can trust the same issuer later, without keys registered by hand.

## Options compared

| Option                                                                                  | Actions callers                            | Platform callers                       | Keys                                 | Outcome                                                                                                                                                 |
|-----------------------------------------------------------------------------------------|--------------------------------------------|----------------------------------------|--------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| octo-sts on the platform, behind a caller gate                                          | Yes, OIDC                                  | Yes, service-account tokens            | OpenBao only                         | Chosen                                                                                                                                                  |
| The same without a gate                                                                 | Yes                                        | Yes                                    | OpenBao only                         | Rejected: anyone can spend the Apps' quota, and one loose policy admits outsiders                                                                       |
| Two brokers: a public one, and an internal one for the agents' and Crossplane's Apps    | Yes                                        | Yes                                    | OpenBao only                         | Rejected by the maintainer for one broker and one pair of Apps. The gate gives the same caller boundary                                                 |
| One broker for internal and external work, with botantler-1 and botantler-2 made public | Yes                                        | Yes                                    | OpenBao only                         | Rejected: any account could install the Apps, so only configuration would stop the broker from minting a release-capable token outside the organization |
| Customers call the brokers for their own repositories                                   | Yes                                        | No                                     | OpenBao only                         | Rejected by the maintainer: the brokers serve his systems only, so no one else can rely on them to reach his customers or his systems                   |
| octo-sts on Cloud Run or AWS Lambda                                                     | Yes                                        | Only with the cluster issuer published | A cloud secret store                 | Rejected: adds a vendor, moves the keys out of OpenBao, and removes no dependency that recovery needs                                                   |
| Anonymous reads of the issuer's documents on the API server                             | Yes                                        | Yes                                    | OpenBao only                         | Replaced on 2026-11-28: turns on anonymous access, rewrites the Dex login, and ties the issuer to an IP address                                         |
| OpenBao issues the workloads' identity tokens                                           | Yes                                        | Yes                                    | OpenBao only                         | Rejected on 2026-11-28: the secret store would become an identity provider, and every exchange would need it unsealed                                   |
| A separate App for Crossplane's administration permissions                              | Yes                                        | Yes                                    | One key outside the broker           | Rejected by the maintainer on 2026-11-28 for fewer Apps to maintain                                                                                     |
| OpenBao with a GitHub secrets plugin                                                    | Only if GitHub's runners can reach OpenBao | Yes                                    | OpenBao                              | Rejected: exposes the secret store to the internet, and the plugin's OpenBao compatibility is unverified                                                |
| External Secrets `GithubAccessToken` generator                                          | No                                         | Yes                                    | Copied into every consumer namespace | Rejected: serves platform callers only                                                                                                                  |
| GitHub's own OIDC exchange (`create-github-app-token` v3.4.0-beta)                      | Yes                                        | No                                     | None for callers                     | Watched: beta, Actions only, controls not yet documented. If it becomes generally available, Actions callers may use it directly                        |
| Organization secrets (today)                                                            | Yes                                        | No                                     | Every workflow                       | Replaced                                                                                                                                                |

Hosting elsewhere would make the broker survive a platform outage, but the outage would still stop
nothing that recovery needs, and the keys would have to leave OpenBao or the broker would still
depend on the platform's OpenBao. Google's *Building Secure and Reliable Systems* (chapter 9) asks
that emergency access not depend on the normal credential service. Here the emergency path is an
organization admin, so it does not.

## Consequences

- No caller stores a GitHub credential. Each token is short-lived, narrowly scoped and revoked after
  use, and each grant is a reviewed file.
- Only allowed callers reach octo-sts. Everyone else is refused by a signature check, without a
  GitHub call. Cloudflare absorbs floods in front of the cluster, and the per-pod budget stops an
  allowed caller in a loop.
- No one but the maintainer's systems can get a token from either broker, customers included. The
  gate and the required policy check hold no caller entries for customers.
- A platform outage pauses automation that needs an App token, such as release tags, auto-merge
  arming, template sync, skill updates and the agents. It never blocks the platform's own repair.
- The agents' pull requests come from botantler-1 or botantler-2 instead of devantler-tech-engineering. The merge
  and review rules that trust the botantler Apps must tell agent work apart from programmed
  automation by its branch namespace, not by its author.
- octo-sts is pre-1.0 and releases often. Its image is pinned by digest and updated by reviewed
  pull requests. Without a sticky store (Firestore or DynamoDB), it keeps an unpinned exchange on
  no particular App, so a policy that writes check runs pins one (decision 4).
- The cluster's service-account issuer is public. Its two documents hold public keys only, but for
  everyone who fetches them they are part of the trust: whoever could change what that address serves
  could forge a workload's identity to octo-sts. The gate in front of it holds the key itself and would
  refuse such a token. The proxy serves only those two paths, and changes to it are reviewed like the gate.
- A rebuilt cluster keeps the issuer's name and publishes its new keys. The gate's pinned key and the
  Anthropic federation's inline keys are then changed by hand.
- Both botantler Apps hold every permission any caller needs, administration included. A token is
  narrow because of its policy, the gate and the required policy check, not because of its App.
- The migration runs in order under #5166:
  1. The platform runs the broker with both Apps, behind the caller gate.
  2. Every repository gets the required policy check. Then `devantler-tech/.github`'s shared workflows
     move to the broker, with organization policies.
  3. The remaining repository workflows move.
  4. The cluster gets its public issuer in decision 10's order, tested on a local cluster first. Then
     platform callers move: the agents and Crossplane's GitHub provider. Then their Apps retire.
  5. The organization App secrets are deleted.
  6. When work outside the organization first needs a token, the external broker joins with its
     public App, its gate and its list of named customer accounts.
