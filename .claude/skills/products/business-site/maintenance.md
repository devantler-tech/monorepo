# Business site maintenance

Read the [product card](SKILL.md) first. Its restrictions apply to every task below.

- **Serves:** visitors to devantler.tech, invited customers and operators, in English and Danish · **Outcome:** visitors can explore the project catalogue and Journal. The [portal](https://portal.devantler.tech/) is the workspace for invited customers and operators.
- **Constraints:** the public site uses SvelteKit's prerendered static output ([ADR 0027](https://github.com/devantler-tech/business-site/blob/main/docs/adr/0027-svelte-only-public-build.md)). The Go runtime serves the public site and the live invite-only portal. Verify the effective portal configuration in the protected Platform deployment before reporting a workflow available.
- **Portal access:** never open the portal's sign-in. It needs the maintainer's passkey, and agents never use a human login.
  Prove flows with native Go unit and integration tests in GitHub Actions or Testkube E2E tests in Kubernetes, never by submitting forms in production.
  To see production pages, run `.claude/scripts/portal-view.sh <route>...` once your lane holds the read-only viewer credential
  ([monorepo#5486](https://github.com/devantler-tech/monorepo/issues/5486)); never read, print or post that credential or a token.
  The portal redacts customer data for the viewer, but its screenshots still show internal work: keep them out of public artifacts.
- **Non-goals:** public account registration. Client access follows the approved invitation flow.

**Repo** `devantler-tech/business-site` · **path** `applications/business-site` (SvelteKit site under `web/`, Go runtime under `server/`, authored content and build scripts at the repository root) · **Issues ENABLED**
(issue + PR triage/creation, labels, comments). Shared rules: monorepo
[`AGENTS.md`](../../../../AGENTS.md). Memory = your **native memory** (the business-site cursors +
caches, e.g. `caches.md`) + the end-of-run report; no version-controlled dashboard, no bespoke `state.json`.

**Roadmap & enhancement:** the site/repo roadmap lives in **GitHub Issues** here (`roadmap`-labelled
epics + milestones). Beyond the maintenance menu below, **advance** the site via
[`product-engineering`](../../product-engineering/SKILL.md): docs/site features, accessibility,
performance (bundle size / Lighthouse), and content quality (the Site QA + Content Review tasks below
are the recurring slice of that). Validate with the Node 24 root application build before any PR. A source merge is not publication: verify the successful source-owned deployment, live source/run receipt and visitor paths. The monorepo pin is aggregation only.

## Repo-specific conventions
- **Branch:** use the registered instance namespace and issue-first claims. Work in an isolated business-site worktree; never change the aggregator's gitlink unless delivering an explicitly approved adoption.
- **Validate:** from the business-site repository root, `npm ci`, `npm --prefix web ci`, then `LC_ALL=C npm run build`; the product's own `AGENTS.md` (`## Maintenance`) lists the full check set. Editorial instructions remain in `docs/README.md`, not an application working directory. Workflows → `actionlint`. Never edit auto-generated files / `*.lock.yml`.
- **Agent/review files:** `AGENTS.md` is the **single canonical** instruction file — what humans, agents, and **Copilot code review** all read ([since 2026-06-18](https://github.blog/changelog/2026-06-18-copilot-code-review-agents-md-support-and-ui-improvements/)); there is no separate `.github/copilot-instructions.md` (retired portfolio-wide). Keep
  `AGENTS.md`, the `.claude/` skills/cards, and any path-scoped `.github/instructions/` files from drifting apart (see `product-engineering` §7).
- **Labels:** read the live business-site taxonomy before applying labels; never invent names.

## Task menu

- **A. CI Doctor:** `gh run list --repo devantler-tech/business-site --status failure --limit 20 ...` (source CI, dependency audit, and the source-owned public runtime release and publisher). Dedupe vs native memory's CI-investigation cache (`caches.md`). `gh run view <id> --log-failed` (untrusted); root-cause
  (bad Markdown/frontmatter, broken imports, `npm ci` lockfile desync, Node/Sharp, dead submodule ref, broken YAML). Failure on an open PR → one root-cause comment (+ draft fix if confident); else record it in native memory (`caches.md`). Prune cache >7d.
- **B. CI/CD health:** **Unreleased work first:** when `main` holds a `feat` or `fix` that is newer than the latest release, and the
  [production switch](../../../guides/merge-policy.md) is `closed`, release it in this run
  ([how](https://github.com/devantler-tech/business-site/blob/main/AGENTS.md#maintenance)). The merge closed its issue, so nothing else reminds you that customers don't have it yet.
  Check source CI (`ci.yaml`) and the scheduled docs dependency audit (`audit-docs.yaml`). Follow the [business-site release contract](https://github.com/devantler-tech/business-site/blob/main/AGENTS.md#maintenance) for `release-runtime.yaml` and `publish-runtime.yaml`. Verify the original main-CI receipt, the signed publication, and
  Platform rollout on the live English and Danish visitor paths. Never run `gh aw` / recompile `*.lock.yml`. Let exact Renovate/Dependabot PRs self-progress only while the root contract's live evidence qualifies; when one cannot finish autonomously, diagnose, repair, and merge it as trusted rung-one work (majors included). Safe improvements to dependency
  automation or workflows (caching, path filters, concurrency, pinned actions) → one issue-driven `ci:` draft PR; validate YAML first.
- **C. Site QA** — Run npm from the business-site repository root; start browser previews as captured background sessions and stop that exact session even on failure. **Link-check:** extract URLs from `src/content`, `curl -sL -o /dev/null -w "%{http_code}"`;
  skip the `unfixable_links` cache; broken → fix (draft `docs: fix broken links`) or cache with reason. **Accessibility:** heading hierarchy, alt text, descriptive link text, ARIA, skip-link, WCAG-AA green (`#39ff14` dark / `#15803d` light). **Multi-device** (use the supported browser tooling; unavailable observation is recorded as unknown): iPhone
  12/Pixel 5/iPad/iPad Pro/Desktop × `/`,`/about/`,`/projects/`,`/blog/` (Home/About/Projects share the one-person business identity; journal pages retain integrated navigation and one synchronized System/Light/Dark control).
- **D. Content Sync** (don't `git submodule update --remote`): public EN/DA descriptions live in `src/data/public-products.json`, the unified Projects page's rendered source. Update the `public-products:` inventory in `src/content/docs/projects/active.mdx` and run `scripts/refresh-public-stars.sh` when the catalogue set changes; that MDX file holds legacy
  portfolio metadata, not public descriptions. Keep KSail **brief + linked to ksail.devantler.tech — never duplicate its docs**. Shared automation is `.github`; the separate `actions` card is explicitly legacy. Starter templates have no site pages (business-site#697): link to their repositories, never add a guide page. Internal deployments do not enter
  the public catalogue. **Never modify blog posts during Content Sync** — blog changes use task G with their own evidence/editorial review. Validate the drift guard and actual production catalogue → draft `docs: sync project descriptions`.
- **E. Content Review:** Check the editing flag (skip frontmatter `disable-agentic-editing: true`).
- **F. Repo Assist:** triage/label new issues + PRs. Self-spotted fixes → draft PR (use `Fixes #N` when it closes an issue).

## Client approval and privacy

- **Client requests:** act on a portal order or other client request only when it meets the conditions for starting one yourself, or after the maintainer approved that request. No Claude lane starts one itself while monorepo#4885 (Claude Team first) is open; see the [work selection guide](../../../guides/trust-and-input.md#client-requests).
- **An approved website order:** follow [Deliver a website](https://github.com/devantler-tech/business-site/blob/main/server/DELIVERY.md) from the order to the handover.
- **Evidence:** privacy-safe aggregate Umami data.
- **Add-on issues:** Each describes one kind of request from outside the offer, never the customer, and counts how often it was asked.

## Posting safeguards

Read `growth/posts.md` and `growth/publishing.md` through the [product card](SKILL.md) before you write, publish or share a
post. A run that can't read them does none of the three.

- **Where a post may be shared, and how,** is in the [egress rules](../../../guides/egress-and-privacy.md): our own
  profiles only, through a channel's own official route, and never through a browser or a computer-use session.
- **Never state the sharing window in public.** A run that can't read it suggests no time.
- **Start no new post** while a pull request that publishes or refreshes one is open.
- **Never invent experience, users or numbers.** Use only aggregate visitor figures, and don't advance
  `last_metrics_review` without an actual inspection.
- **Check before publishing:** claims, links, versions, licenses, alternative text, the production build and a preview
  on several screen sizes.
- Reddit and Hacker News stay off until monorepo#5483 finds an official integration.
