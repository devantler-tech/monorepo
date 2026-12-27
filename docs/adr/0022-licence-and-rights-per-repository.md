# ADR 0022: One licence decision for every repository

Status: Proposed. The maintainer decided the terms marked "2026-12-23" on that date. The other rows
record terms that already applied and do not change.

Date: 2026-12-23

Issue: [#4548](https://github.com/devantler-tech/monorepo/issues/4548), in the epic
[#4547](https://github.com/devantler-tech/monorepo/issues/4547)

## Context

The organization has 30 active repositories. All are public and none is archived. Before this review,
seven of them had no licence file for their contents.

Each repository was read at the revision below: its licence, README, full commit history, contributors,
copied third-party material, images, dependency licences and what it publishes. This record is a
dated engineering review, not a legal opinion or a promise that nothing was missed.

## Decision

| Repository                                                                                                                     | Revision       | Terms                                                                    | Reason                                                                                                |
|--------------------------------------------------------------------------------------------------------------------------------|----------------|--------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------|
| [`agent-plugins`](https://github.com/devantler-tech/agent-plugins/tree/7447b731e4c9)                                           | `7447b731e4c9` | PolyForm Shield 1.0.0 (2026-12-23)                                       | Ordinary use stays open; competing products need an agreement. Third-party skills keep their licences |
| [`ksail`](https://github.com/devantler-tech/ksail/tree/139e2c9ea118)                                                           | `139e2c9ea118` | PolyForm Shield 1.0.0; documentation Apache-2.0                          | Same boundary as Agent Plugins                                                                        |
| [`world-at-ruin`](https://github.com/devantler-tech/world-at-ruin/tree/0f77367f2428)                                           | `0f77367f2428` | Own source-available licence, player agreement and contributor agreement | A game, not a reusable library                                                                        |
| [`platform`](https://github.com/devantler-tech/platform/tree/04f18266eeb2)                                                     | `04f18266eeb2` | All rights reserved, public to read (2026-12-23)                         | Shows how we work; not meant for reuse                                                                |
| [`monorepo`](https://github.com/devantler-tech/monorepo/tree/c0d8423a20cd)                                                     | `c0d8423a20cd` | All rights reserved, public to read (2026-12-23)                         | Shows how we work; not meant for reuse                                                                |
| [`business-site`](https://github.com/devantler-tech/business-site/tree/58a613b4db51)                                           | `58a613b4db51` | All rights reserved, public to read (2026-12-23)                         | Shows how we work; not meant for reuse                                                                |
| [`fleetdm`](https://github.com/devantler-tech/fleetdm/tree/a30b6b781980)                                                       | `a30b6b781980` | All rights reserved, public to read (2026-12-23)                         | Shows how we work; not meant for reuse                                                                |
| [`kyverno-policies`](https://github.com/devantler-tech/kyverno-policies/tree/7b9001618391)                                     | `7b9001618391` | Apache-2.0 (2026-12-23)                                                  | The public platform template uses it                                                                  |
| [`kturbine`](https://github.com/devantler-tech/kturbine/tree/7be44e7c128e)                                                     | `7be44e7c128e` | PolyForm Shield 1.0.0                                                    | Our own engine; others may use it, but not to compete with it                                         |
| [`khoist`](https://github.com/devantler-tech/khoist/tree/88dc15dd8000)                                                         | `88dc15dd8000` | Apache-2.0                                                               | Adoption matters more than restriction                                                                |
| [`application-template`](https://github.com/devantler-tech/application-template/tree/4fc05badfcdf)                             | `4fc05badfcdf` | Apache-2.0                                                               | Made to be copied                                                                                     |
| [`platform-template`](https://github.com/devantler-tech/platform-template/tree/fa0d771337e8)                                   | `fa0d771337e8` | Apache-2.0                                                               | Made to be copied                                                                                     |
| [`provider-anthropic`](https://github.com/devantler-tech/provider-anthropic/tree/d766c7241754)                                 | `d766c7241754` | Apache-2.0                                                               | Building block for the Crossplane community                                                           |
| [`provider-cloudflare`](https://github.com/devantler-tech/provider-cloudflare/tree/0f6ac289cf14)                               | `0f6ac289cf14` | Apache-2.0                                                               | Building block for the Crossplane community                                                           |
| [`provider-healthchecks`](https://github.com/devantler-tech/provider-healthchecks/tree/2b9d62cbd802)                           | `2b9d62cbd802` | Apache-2.0                                                               | Building block for the Crossplane community                                                           |
| [`provider-stalwart`](https://github.com/devantler-tech/provider-stalwart/tree/96dfbe6d9cb4)                                   | `96dfbe6d9cb4` | Apache-2.0                                                               | Building block for the Crossplane community                                                           |
| [`provider-umami`](https://github.com/devantler-tech/provider-umami/tree/38470f82e25a)                                         | `38470f82e25a` | Apache-2.0                                                               | Building block for the Crossplane community                                                           |
| [`provider-upjet-unifi`](https://github.com/devantler-tech/provider-upjet-unifi/tree/caf539db5908)                             | `caf539db5908` | Apache-2.0                                                               | Building block for the Crossplane community                                                           |
| [`.github`](https://github.com/devantler-tech/.github/tree/663747911db0)                                                       | `663747911db0` | Apache-2.0                                                               | Shared tooling with little to protect                                                                 |
| [`setup-agent-skills-action`](https://github.com/devantler-tech/setup-agent-skills-action/tree/89cac6a3bbf3)                   | `89cac6a3bbf3` | Apache-2.0                                                               | Shared tooling with little to protect                                                                 |
| [`update-agent-skills-action`](https://github.com/devantler-tech/update-agent-skills-action/tree/25509e1cb271)                 | `25509e1cb271` | Apache-2.0                                                               | Shared tooling with little to protect                                                                 |
| [`guard-installed-skill-edits-action`](https://github.com/devantler-tech/guard-installed-skill-edits-action/tree/19994b9f1251) | `19994b9f1251` | Apache-2.0                                                               | Shared tooling with little to protect                                                                 |
| [`homebrew-tap`](https://github.com/devantler-tech/homebrew-tap/tree/5eaff965e3f9)                                             | `5eaff965e3f9` | Apache-2.0                                                               | Shared tooling with little to protect                                                                 |
| [`anthropic`](https://github.com/devantler-tech/anthropic/tree/4c93fdd618b1)                                                   | `4c93fdd618b1` | Apache-2.0                                                               | Already granted; generic setup with little to protect                                                 |
| [`aws`](https://github.com/devantler-tech/aws/tree/f70f973dbd6d)                                                               | `f70f973dbd6d` | Apache-2.0                                                               | Already granted; generic setup with little to protect                                                 |
| [`bookkeeper`](https://github.com/devantler-tech/bookkeeper/tree/58fcc7c5a87d)                                                 | `58fcc7c5a87d` | Apache-2.0                                                               | Already granted; generic setup with little to protect                                                 |
| [`cloudflare`](https://github.com/devantler-tech/cloudflare/tree/1ae2bc27f685)                                                 | `1ae2bc27f685` | Apache-2.0                                                               | Already granted; generic setup with little to protect                                                 |
| [`healthchecks`](https://github.com/devantler-tech/healthchecks/tree/4a4348919317)                                             | `4a4348919317` | Apache-2.0                                                               | Already granted; generic setup with little to protect                                                 |
| [`unifi`](https://github.com/devantler-tech/unifi/tree/873cb51f56f4)                                                           | `873cb51f56f4` | Apache-2.0                                                               | Already granted; generic setup with little to protect                                                 |
| [`ascoachingogvaner`](https://github.com/devantler-tech/ascoachingogvaner/tree/76f0f0e34ca4)                                   | `76f0f0e34ca4` | No reuse granted                                                         | Holds material that belongs to other people; see below                                                |
| [`wedding-app`](https://github.com/devantler-tech/wedding-app/tree/06db0c1e7fef)                                               | `06db0c1e7fef` | No reuse granted                                                         | Holds material that belongs to other people; see below                                                |

Three rules apply to every row:

- A licence change covers new versions only. Versions already published keep the terms they had.
- Public material is not secret, whatever its licence. New work whose value depends on secrecy starts
  in a private repository.
- A new repository states its terms in a licence file and its README before it becomes public.

## Findings

- **Contributors.** Apart from bots and coding tools, the maintainer wrote every change except two
  contributions to KSail. Both were made under KSail's current licence, which its contribution guide
  applies to every contribution. Offering those parts under other terms would need the contributors'
  agreement.
- **Dependencies.** No dependency was found whose licence conflicts with the terms above. KSail's build
  refuses licences outside an approved list. The UniFi provider stays on the last open-source
  Terraform version.
- **Copied code.** Copied libraries in KSail, Platform and the website ship with their licences. Agent
  Plugins records the licence of every skill it bundles.
- **Game and website images.** World at Ruin records the origin of its character models. The website
  records its illustrations and some screenshots, but not who took its portrait photos.
- **Client sites.** The maintainer confirmed on 2026-12-23 that written permission exists to publish the
  text, photos and code of both client sites. The evidence stays private. The sites still grant no reuse.

## Still to do

- **Add missing third-party notices.** KSail and Platform hold copies of public skills without all of
  the notices their licences ask for. KHoist, Bookkeeper, the Crossplane providers and World at Ruin
  publish programs without a list of the open-source code inside. Tracked in
  [#5578](https://github.com/devantler-tech/monorepo/issues/5578).

## Consequences

- Readers can see what they may do with each repository.
- Restricted repositories are not open source and may be left out of open-source lists.
- Licences do not stop someone from building the same idea independently.
- Review this table when a repository is added, changes its terms or accepts outside contributions.
