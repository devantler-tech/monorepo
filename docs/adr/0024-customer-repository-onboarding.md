# ADR 0024: Customer repository onboarding

Status: Proposed. The maintainer chose one customer App and two onboarding paths on
31 December 2026. This record specifies how the portal will apply that decision.

Date: 2026-12-30

Issue: [business-site#2214][issue] · [Maintainer decision][decision]

## One public App for customer repositories

Customers install one public GitHub App on the repositories they choose. The App requests the
permissions needed for the customer workflows we support. GitHub shows that grant during
installation. Every portal operation still needs its own authorization, and the external service
scopes each short-lived token to one repository and the single operation being performed.

This proposal changes the account allowlist and separate repository trust policy in
[ADR 0020, decision 6][external-broker] for the onboarding paths described here. A verified GitHub
installation and a portal workspace binding establish which repository may be used. The external
access service and its credentials stay separate from the internal broker. Existing rules still
govern access outside these paths and continue to apply until this proposal is adopted.

## Install and connect from the portal

1. A portal workspace owner opens **Connect a GitHub repository**. The portal sends them to
   the App's GitHub install page with expiring, single-use state bound to their workspace,
   portal session and linked GitHub user. On return it consumes the state atomically and
   confirms that the session and workspace authority still match.
2. The installation ID on return is a hint. Using the person's GitHub authorization, the portal
   verifies that the installation is theirs and that they can administer each repository they
   select. It shows only repositories available through that verified installation. Missing
   authority stops the connection. For changes to repository access, the portal guides the
   customer to GitHub's installation settings and refreshes the list on return.
   [Setup URL][setup-url] · [User-visible installations][user-installations] ·
   [Managing an installation][manage-installation]
3. Bind the App, installation, GitHub owner and repository IDs to that workspace. Refuse a
   repository already bound to another workspace. Verify the owner ID during access so a
   repository can be renamed and a transfer requires a new connection. The workspace shows the
   repository, its onboarding state, and a disconnect action.

## Register a project in either of two ways

- **From GitHub.** The customer adds `.github/devantler-tech.yaml` on the default branch of a
  repository the App can access. The file names their workspace and describes its projects. The
  portal registers them only when it can independently verify that an authorized workspace
  owner connected the repository. When the connection is missing, the portal asks the customer
  to confirm it. A workspace reference in the file grants no authority by itself.
- **From the portal.** The customer selects one eligible repository and confirms the proposed
  settings. The portal opens a pull request that adds only `.github/devantler-tech.yaml`.
  It shows the pull request and explains how to merge it. Registration stays pending until the
  portal reads and validates the merged file on the default branch. The customer owns the
  merge. If the file already exists, the portal reads it and shows its onboarding state.

The verified workspace owner can see what the portal has registered. Before the first project
request, the portal asks who the customer is and shows that information next to the request.
The maintainer approves each project by sharing its offer. App installation, repository
connection, a merged settings file and project registration leave project approval pending.

## Scope access to the requested operation

A first-party service handles each operation after it checks the live installation, owner,
selected repository and workspace binding. The file reader can read only the settings file
on the default branch. The onboarding writer can only propose the approved file on a
dedicated branch and open its pull request. Neither gives the customer or an agent a token.
The external service attempts revocation on every exit. GitHub expires installation tokens
after an hour. [Installation tokens][installation-tokens] · [Revoking tokens][revoke-token]

For a request to host an existing project ([business-site#2238][hosting-epic]), the customer
chooses **Host what I already have** for one connected repository. The portal explains that its
code will be read to prepare an offer and records who requested the assessment and for which
repository. A separate read step copies one named commit for that assessment into an isolated
workspace. The copy is untrusted data and is removed when a request is declined, withdrawn or
expires. A withdrawal or disconnect stops new reads and discards an assessment in progress.
Agent work on the repository still requires an approved, paid project and the applicable
client-work rules.

Verify webhook signatures and deduplicate deliveries. Disconnect, suspension, removal or
uninstall disables affected access as soon as the portal observes it. Revoke active tokens and
discard in-progress results for disabled bindings. Recheck live authority before any operation
and before reactivation, and reconcile links daily to catch missed events. Adding a repository to
the installation makes it available to select. [Webhook validation][webhook-validation] ·
[Installation events][installation-events]

## First trial

Keep both paths off by default. Try portal installation and repository-access changes with
personal and organization repositories we control. Exercise a pre-existing settings file and
a portal-created pull request, including pending status before merge and a successful
registration after merge. Verify that a file referencing another workspace, an unauthorized
repository, a forged or repeated return, and a missing or revoked grant cannot register a project.
Confirm that the onboarding pull request changes only the settings file, and that registration
and merge leave the project waiting for approval. Verify the assessment starts only after the
explicit request and can read only the selected repository. Customer rollout follows this trial.

[issue]: https://github.com/devantler-tech/business-site/issues/2214
[decision]: https://github.com/devantler-tech/monorepo/issues/5933#issuecomment-8249437195
[hosting-epic]: https://github.com/devantler-tech/business-site/issues/2238
[external-broker]: 0020-one-github-token-broker.md#decision
[setup-url]: https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/about-the-setup-url
[user-installations]: https://docs.github.com/en/rest/apps/installations#list-app-installations-accessible-to-the-user-access-token
[manage-installation]: https://docs.github.com/en/apps/using-github-apps/reviewing-and-modifying-installed-github-apps
[installation-tokens]: https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-an-installation-access-token-for-a-github-app
[revoke-token]: https://docs.github.com/en/rest/apps/installations#revoke-an-installation-access-token
[webhook-validation]: https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries
[installation-events]: https://docs.github.com/en/webhooks/webhook-events-and-payloads#installation_repositories
