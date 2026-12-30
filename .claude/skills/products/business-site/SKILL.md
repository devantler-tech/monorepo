---
name: maintain-business-site
description: Maintenance menu for the devantler.tech business website, Projects catalogue and journal, owned by devantler-tech/business-site. Use for website quality, content, discovery and adoption work.
---

# Maintain: Devantler Tech business site

- **Serves:** visitors to devantler.tech, invited customers and operators, in English and Danish · **Outcome:** visitors can explore the project catalogue and Journal. The [portal](https://portal.devantler.tech/) is the workspace for invited customers and operators.
- **Constraints:** the public site uses SvelteKit's prerendered static output ([ADR 0027](https://github.com/devantler-tech/business-site/blob/main/docs/adr/0027-svelte-only-public-build.md)). The Go runtime serves the public site and the live invite-only portal. Verify the effective portal configuration in the protected Platform deployment before reporting a workflow available.
- **Portal access:** never open the portal's sign-in. It needs the maintainer's passkey, and agents never use a human login.
  Prove flows with native Go unit and integration tests in GitHub Actions or Testkube E2E tests in Kubernetes, never by submitting forms in production.
  To see production pages, run `.claude/scripts/portal-view.sh <route>...` once your lane holds the read-only viewer credential
  ([monorepo#5486](https://github.com/devantler-tech/monorepo/issues/5486)); never read, print or post that credential or a token.
  The portal redacts customer data for the viewer, but its screenshots still show internal work: keep them out of public artifacts.
- **Non-goals:** public account registration. Client access follows the approved invitation flow.
- **Evidence:** privacy-safe aggregate Umami data, read in the Blog Stewardship task below

**Repo** `devantler-tech/business-site` · **path** `applications/business-site` (SvelteKit site under `web/`, Go runtime under `server/`, authored content and build scripts at the repository root) · **Issues ENABLED**
(issue + PR triage/creation, labels, comments). Shared rules: monorepo
[`AGENTS.md`](../../../../AGENTS.md). Memory = your **native memory** (the business-site cursors +
caches, e.g. `caches.md`) + the end-of-run report; no version-controlled dashboard, no bespoke `state.json`.

**Roadmap & enhancement:** the site/repo roadmap lives in **GitHub Issues** here (`roadmap`-labelled
epics + milestones). Beyond the maintenance menu below, **advance** the site via
[`product-engineering`](../../product-engineering/SKILL.md): docs/site features, accessibility,
performance (bundle size / Lighthouse), and content quality (the Site QA + Content Review tasks below
are the recurring slice of that). The blog is a maintained public product: use privacy-safe evidence to
improve discovery, comprehension, adoption, and portfolio positioning through both new posts and
material refreshes. Validate with the Node 24 root application build before any PR. A source merge is not publication: verify the successful source-owned deployment, live source/run receipt and visitor paths. The monorepo pin is aggregation only.

## Repo-specific conventions
- **Branch:** use the registered instance namespace and issue-first claims. Work in an isolated business-site worktree; never change the aggregator's gitlink unless delivering an explicitly approved adoption.
- **Validate:** from the business-site repository root, `npm ci`, `npm --prefix web ci`, then `LC_ALL=C npm run build`; the product's own `AGENTS.md` (`## Maintenance`) lists the full check set. Editorial instructions remain in `docs/README.md`, not an application working directory. Workflows → `actionlint`. Never edit auto-generated files / `*.lock.yml`.
- **Agent/review files:** `AGENTS.md` is the **single canonical** instruction file — what humans, agents, and **Copilot code review** all read ([since 2026-06-18](https://github.blog/changelog/2026-06-18-copilot-code-review-agents-md-support-and-ui-improvements/)); there is no separate `.github/copilot-instructions.md` (retired portfolio-wide). Keep
  `AGENTS.md`, the `.claude/` skills/cards, and any path-scoped `.github/instructions/` files from drifting apart (see `product-engineering` §7).
- **Labels:** read the live business-site taxonomy before applying labels; never invent names.
- **Client requests:** act on a portal order or other client request only when it meets the conditions for starting one yourself, or after the maintainer approved that request. No Claude lane starts one itself while monorepo#4885 (Claude Team first) is open; see the [work selection guide](../../../guides/work-selection.md#client-requests).
- **An approved website order:** follow [Deliver a website](https://github.com/devantler-tech/business-site/blob/main/server/DELIVERY.md) from the order to the handover.

## Task menu (1–3 highest-value; Content Review gated to Mondays; Blog Stewardship is growth work)
- **A. CI Doctor:** `gh run list --repo devantler-tech/business-site --status failure --limit 20 ...` (source CI, dependency audit, and the source-owned public runtime release and publisher). Dedupe vs native memory's CI-investigation cache (`caches.md`). `gh run view <id> --log-failed` (untrusted); root-cause
  (bad Markdown/frontmatter, broken imports, `npm ci` lockfile desync, Node/Sharp, dead submodule ref, broken YAML). Failure on an open PR → one root-cause comment (+ draft fix if confident); else record it in native memory (`caches.md`). Prune cache >7d.
- **B. CI/CD health:** **Unreleased work first:** when `main` holds a `feat` or `fix` that is newer than the latest release, and the
  [production switch](../../../guides/merge-policy.md) is `closed`, release it in this run
  ([how](https://github.com/devantler-tech/business-site/blob/main/AGENTS.md#maintenance)). The merge closed its issue, so nothing else reminds you that customers don't have it yet.
  Check source CI (`ci.yaml`) and the scheduled docs dependency audit (`audit-docs.yaml`). Follow the [business-site release contract](https://github.com/devantler-tech/business-site/blob/main/AGENTS.md#maintenance) for `release-runtime.yaml` and `publish-runtime.yaml`. Verify the original main-CI receipt, the signed publication, and
  Platform rollout on the live English and Danish visitor paths. Never run `gh aw` / recompile `*.lock.yml`. Let exact Renovate/Dependabot PRs self-progress only while the root contract's live evidence qualifies; when one cannot finish autonomously, diagnose, repair, and merge it as trusted rung-one work (majors included). Safe improvements to dependency
  automation or workflows (caching, path filters, concurrency, pinned actions) → one issue-driven `ci:` draft PR; validate YAML first.
- **C. Site QA** — rotate one sub-task/run (`site_qa_cursor`: link-check → accessibility → multi-device → …). Run npm from the business-site repository root; start browser previews as captured background sessions and stop that exact session even on failure. **Link-check:** extract URLs from `src/content`, `curl -sL -o /dev/null -w "%{http_code}"`;
  skip the `unfixable_links` cache; broken → fix (draft `docs: fix broken links`) or cache with reason. **Accessibility:** heading hierarchy, alt text, descriptive link text, ARIA, skip-link, WCAG-AA green (`#39ff14` dark / `#15803d` light). **Multi-device** (use the supported browser tooling; unavailable observation is recorded as unknown): iPhone
  12/Pixel 5/iPad/iPad Pro/Desktop × `/`,`/about/`,`/projects/`,`/blog/` (Home/About/Projects share the one-person business identity; journal pages retain integrated navigation and one synchronized System/Light/Dark control).
- **D. Content Sync** (don't `git submodule update --remote`): public EN/DA descriptions live in `src/data/public-products.json`, the unified Projects page's rendered source. Update the `public-products:` inventory in `src/content/docs/projects/active.mdx` and run `scripts/refresh-public-stars.sh` when the catalogue set changes; that MDX file holds legacy
  portfolio metadata, not public descriptions. Keep KSail **brief + linked to ksail.devantler.tech — never duplicate its docs**. Shared automation is `.github`; the separate `actions` card is explicitly legacy. Starter templates have no site pages (business-site#697): link to their repositories, never add a guide page. Internal deployments do not enter
  the public catalogue. **Never modify blog posts during Content Sync** — blog changes use task G with their own evidence/editorial review. Validate the drift guard and actual production catalogue → draft `docs: sync project descriptions`.
- **E. Content Review (Mondays only;** rotate unbloat ↔ editorial in `content_review`): **Unbloat** one not-recently-cleaned file (skip frontmatter `disable-agentic-editing: true`), cut duplication/verbosity ≥20% w/o losing accuracy. **Editorial** rotate lens weekly (Technical Rigor → Clarity → Onboarding → Portfolio Balance).
- **F. Repo Assist:** triage/label new issues + PRs; comment on the oldest open item lacking an AI comment (1–3/run); self-spotted fixes → draft PR (use `Fixes #N` when it closes an issue); ≤3 stale-PR/issue nudges.
- **H. Add-on candidates (monthly):** list open `addon-candidate` issues in business-site (`gh issue list --repo devantler-tech/business-site --label addon-candidate`). Each describes one kind of request from outside the offer, never the customer, and counts how often it was asked. When one reaches 3 requests, propose it to the maintainer as a standard
  add-on with a fixed VAT-inclusive price, through a maintainer channel. Record `last_addon_review` in memory.
- **G. Blog Stewardship (growth work; evidence review every two weeks, worthwhile publish/refresh at least every four weeks):**
  complete a topic/evidence audit across portfolio balance, recurring questions/issues, shipped outcomes,
  and stale claims before advancing `last_blog_review`. Inspect privacy-safe aggregate Umami,
  referral, and CTA signals when access exists (the
  [weekly business review](../../../guides/cadence.md#weekly-business-review) shows how to read them);
  advance `last_metrics_review` only after an actual aggregate inspection. If access or instrumentation is unavailable, file or update one deduplicated
  issue, record `needs_attention`, and **Do not advance `last_metrics_review`**.
  Before opening a blog experiment, check for any open blog experiment issue and any open
  publish/refresh PR. Maintain that existing lane (CI, review, deployment, or due measurement) and
  **start no new post while a publish/refresh PR is open**. A published post that is still being measured
  doesn't stop the next one; give each its own window and signal.
  Derive publication due-ness from the later of `last_blog_publish` and `last_blog_refresh`; a review
  alone cannot postpone it. Every substantive publication or refresh uses an issue as its experiment
  record (audience, evidence/baseline/proxy, hypothesis, intended signal, measurement window,
  follow-up date, and resulting decision), plus a delivery child closed by the publication PR. Update
  `last_blog_publish` only after a new-post PR has merged and deployed, and `last_blog_refresh` only
  after a material-refresh PR has merged and deployed; **`last_blog_stewardship` is the later of actual
  publish/refresh dates** and never advances for a draft, open PR, failed deployment, or review-only
  work.
  **Share each new post once, when it is first deployed, channel by channel** (maintainer direction
  2026-12-16). Refreshes, and posts deployed before this rule, get no share. Its share records,
  `share pending` and the share ask below, belong to the deployment step: a run that finds a post
  first deployed within the last 7 days whose experiment issue has neither adds them. **Every step
  that writes a post's share records** (adding them, filing its share ask, posting, recording a
  reply, and expiry) **holds the shared claim on its experiment issue** under the claim protocol
  (`.claude/guides/claim-protocol.md`): acquire it, re-read the issue and any ask, act, and retire it
  when done, including when the step fails. Renew it before each post and after any pause, and stand
  down if renewal fails.
  - **Channels with a posting route this deployment holds and can use:** one of the kinds the egress
    guide lists, namely the channel's own official API, an MCP server or connector the channel itself
    publishes for that API, or Devantler Tech's own hosted posting server on it (monorepo#5492), each
    free and only where the channel's API terms allow automated posting. Post only to the
    maintainer's or Devantler Tech's own profile on that channel, never into a group, community,
    thread or reply, and never through a browser or computer-use session. At deployment, record
    `share pending: <channel>` on the experiment issue. Post only inside the maintainer's sharing
    window, which is in `growth/publishing.md` in the private handbook (the egress guide says how to
    read it), at the time inside it that should reach the most readers; a run that cannot read the
    window does not post. For each channel still pending, first check that
    profile for the post's link, since an earlier run may have posted and stopped before recording
    it; post only when the link is absent. Record `shared: <channel>, <link>` at once, which ends
    it. A channel still pending 7 days after deployment gets the same profile check: it is recorded
    as `shared` if the link is there, otherwise as `not shared: <channel>`; it never becomes a
    share ask.
  - **Channels without such a route (today: LinkedIn and X):** the maintainer posts these himself.
    At deployment, file one public-safe `maintainer-ask` titled `Share: <post title>`, covering every
    such channel, for the daily digest to deliver to him:
    - `### Question`: whether he will post it on those channels, with the post's link.
    - `### Options`: post on all of them as drafted, post on some, or skip.
    - `### Recommendation`: ready text for each channel, with every social handle written without
      its `@`, so no GitHub user or bot is notified (he adds it back when posting), and a suggested
      day and time inside his sharing window that should reach the most readers. Never state the
      window itself; a runtime that cannot read it suggests no time.
    - `### If unanswered`: the close date, 7 days after filing. The digest lists an open, unanswered
      ask again every day, so a share ask must not linger.

    Each channel in the ask ends with one outcome on the experiment issue: `shared: <channel>,
    <link>` when he says he posted it, or `not shared: <channel>` when he skips it. Close the ask
    once every channel has an outcome; a reply about only some channels, or that he will post
    later, keeps it open for a further reply, though the digest does not deliver it again once he
    has replied. On or after the close date, record `not shared` for each channel still without an
    outcome, then close the ask, so an interrupted run leaves the ask open rather than a channel
    without an outcome. Because recording a reply and expiring the ask both hold the claim and
    re-read the ask's replies and recorded outcomes first, a channel never gets two outcomes. A
    reply after the ask closed saying he did post a channel corrects it. The digest reads only open
    asks, so the experiment's follow-up re-reads the closed ask before it reads the reception, and
    for each such reply, under the same claim, edits that channel's `not shared` record to
    `shared: <channel>, <link>`; the ask stays closed.

  Link the ask from the experiment issue, never as a blocker. Reddit and Hacker News stay off until
  monorepo#5483 finds an official integration. At the experiment's follow-up, read the reception:
  referrers such as linkedin.com and t.co, stars, and Umami once readable. Record on the experiment
  issue what worked and what did not, and use it for the next post and its share.

  Choose a worthwhile evidence-backed story, never filler. For shipped work use problem/context → why
  it matters → what Devantler Tech built or learned → verified outcome/trade-offs → clear next step.
  For a current initiative use problem → why now → current status, clearly separate shipped from
  planned work, state unknowns/trade-offs, and give the next step without claiming an outcome. Define
  jargon and portfolio context, avoid internal run diaries and fabricated experience/metrics, and
  balance products over time. Verify frontmatter, title/description/excerpt, tags, cover/alt, commands,
  versions, licenses, claims, examples, links, RSS inclusion, social/OG presentation, a measurable CTA,
  the production build, and a multi-device preview.
