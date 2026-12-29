# Frontend standard

Use Svelte, SvelteKit and TypeScript for compatible new or materially changed
general-purpose web interfaces. Route changes through the product owners in the
[stack map](../AGENTS.md#stack-map). Existing specialized interfaces follow the
product decisions in [ADR 0013](adr/0013-product-owned-frontend-decisions.md).

## Start a new application

Create the application from the [application template](https://github.com/devantler-tech/application-template#readme).
Choose a starter and run its command in the new checkout.

| What the application needs                                    | Command                                |
| ------------------------------------------------------------- | -------------------------------------- |
| Public pages built to static files                            | `scripts/scaffold.sh svelte-site`      |
| A public website with a server-rendered contact form          | `scripts/scaffold.sh svelte-site-form` |
| A registration form with a signed-in team view and CSV export | `scripts/scaffold.sh svelte-entries`   |
| A general-purpose app with request-specific server logic      | `scripts/scaffold.sh svelte`           |

Add `--tenancy` when the application will run on Platform. The template owns the
toolchain, adapters, checks and deployment instructions. Follow the generated
repository's instructions to build, test and publish.

Choose rendering by route. Prerender stable public content. Render request-specific
or authenticated pages on the server. Use browser code for interactions that need
it and preserve native navigation and form behavior.

## Verify the user path

1. Name the visitor or authenticated workflow and check its current behavior.
   Preserve URLs and redirects, languages, content and images, search metadata,
   keyboard access, and error states.
2. Keep credentials, authorization and sensitive state on the authoritative
   server. Exercise access refusals and private cache and origin boundaries.
   Check the production browser bundle for server-only code and credentials.
3. For a framework change, compare equivalent workloads against the product's
   current implementation. Record toolchain and dependency versions, repeated
   builds, browser-transferred bytes, constrained-device behavior, accessibility
   and hosting requirements. Reuse shared components once two real consumers
   demonstrate a need.
4. Verify the supported dependencies, licenses, and deployment target. Before
   changing any live route, review parity and security evidence, pass current PR
   checks and test the rollback path. After publication from the owning
   repository, verify the live routes before retiring a superseded implementation.

## Product-specific requirements

- The Business Site owns its public Svelte frontend and private Go portal. Check
  English and Danish routes and keep the portal's federated sign-in,
  invitation-only access, customer isolation, server-side payment authority and
  work queue within the reviewed product boundary. Verify cross-customer refusals,
  current roles, session expiry, logout and revocation. Test native forms, server
  errors and accessibility. Follow the
  [Business Site portal acceptance](https://github.com/devantler-tech/business-site/issues/131)
  for authenticated routes and forms.
- The [existing-site conformance issue](https://github.com/devantler-tech/monorepo/issues/4223)
  tracks quality work on existing SvelteKit sites.
- The [starter adoption issue](https://github.com/devantler-tech/monorepo/issues/4224)
  tracks acceptance of the starter in a real consumer.

The [October 2026 inventory and framework comparison](https://github.com/devantler-tech/monorepo/blob/2f47c7b25925145627f44c086de945539903ac4b/docs/frontend-standard.md)
records the earlier baseline and source revisions. [ADR 0013](adr/0013-product-owned-frontend-decisions.md)
records why the comparison ended and which product decisions took effect.
