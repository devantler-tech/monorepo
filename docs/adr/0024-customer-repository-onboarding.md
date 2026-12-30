# ADR 0024: Customer repository onboarding

Status: Proposed, pending maintainer approval.

Date: 2026-12-30

Issue: [business-site#2214][issue]

[ADR 0020, decision 6][external-broker] requires a separate broker for customer repositories,
an account allowlist maintained in the platform repository, and a trust policy reviewed in the
customer’s repository. Onboarding needs permission to read one file from a repository the
customer selected, and an offer to host an existing project needs its code as well. This
proposal replaces the allowlist and repository trust policy for those two reads with a verified
GitHub installation and a portal record that links the repository to the customer’s workspace.
It keeps the external access service and its credentials separate from the internal broker.
Decision 6 continues to govern access while this proposal awaits approval, and any external work
beyond these reads afterwards.

The maintainer approves each new project, by sharing the offer. Customers and workspaces are
never approved. Connecting a repository, adding a settings file or hearing nothing back does not
count as an approval. The maintainer can decide on the two reads together or separately.

## Use two Apps, starting with read-only onboarding

A single App makes setup one installation. It also asks the customer to grant write permissions
during setup if we intend to write later. Issuing a narrower token for onboarding limits that
token, while the App itself retains the permissions the customer granted. [GitHub App permissions][permissions]

Use a public onboarding App with read-only Contents and Metadata. Add a separate write App only
after a design for write access is approved. A paid order would then need a second installation
on the specific repository before any write, limited to the scope of the approved project. The
extra installation keeps write permissions out of the first interaction and gives customers a
separate grant they can revoke. The two Apps would have distinct keys and access services. The internal Apps remain
private and the existing rules for internal callers continue to apply.

## Connect one repository to a workspace

1. A portal workspace owner starts the connection. The portal first asks who the customer is, also
   when the request comes from a settings file or a connected repository, and shows the answer to
   the maintainer next to the request. The portal then stores an expiring, single-use state tied to
   that workspace, the signed-in portal session and its linked GitHub user ID. On return it consumes
   the state atomically and checks that the session and workspace authority still match.
2. Verify the signed-in GitHub identity and use its GitHub App user token to look up the
   installation and repository. Treat the returned installation ID as a candidate. Require
   positive GitHub evidence that the user has administration rights on the selected repository,
   in addition to being able to see it through the installation. Refuse the connection if
   that evidence is unavailable. Require a selected-repositories installation and explicit
   confirmation of one repository in the portal. [Setup URL][setup-url] · [User-visible installations and repositories][user-installations]
3. Store the App, installation, GitHub owner and repository IDs against that workspace.
   Reject conflicting links to another workspace and recheck the owner ID on each access so a
   rename can preserve the link and a transfer requires a new connection. The workspace shows the
   connected repository, the read permission and a disconnect action. The verified GitHub grant
   and this binding allow the onboarding read and nothing more.

## Read and revoke

Only the designated first-party onboarding service may request the read for an active binding.
The external service confirms the live installation, owner, selected repository and read grant
before use. It mints a token scoped to that repository ID with Contents read and GitHub’s
required Metadata read, reads `.github/devantler-tech.yaml` on the default branch, and attempts
revocation on every exit. GitHub expires the token within an hour. Browser and agent callers
receive only the validated result. Treat the file as declarative project data. The file grants
no authority over workspace links, permissions, pricing or orders. Connecting a repository
does not start work and does not approve a project. [Installation tokens][installation-tokens] · [Revoking installation tokens][revoke-token]

Verify each webhook with the onboarding App’s webhook secret before processing it and deduplicate
deliveries. A disconnect, suspension, removal or uninstall disables affected links and stops new
reads and token requests as soon as the portal observes it. Revoke any in-use token and discard
results from work in progress when its link is disabled. Read current GitHub state before
reactivating a link after an event. Adding a repository to an installation never connects it
automatically. Reconcile all links daily to catch missed events. The live check before each read
denies access on a missing or unverifiable grant between reconciliations. [Webhook validation][webhook-validation] · [Installation events][installation-events]

## Read the code for a hosting offer

A customer can ask us to host a project they already have ([business-site#2238][hosting-epic]). We
have to read its code before we can make an offer. The onboarding App can already read contents, so
the customer grants GitHub nothing new. The App’s permission is still not enough on its own:

1. The customer presses **Host what I already have** for one connected repository. The portal says
   that we will read its code to make an offer, and records who asked, when, and for which
   repository ID. Connecting the repository, or a settings file in it, never stands in for this step.
2. The external service makes the same live checks as for the onboarding read. It then mints a
   token for that repository ID with Contents read and Metadata read, and attempts revocation on
   every exit.
3. Only the first-party service that prepares the isolated assessment may request this read. It
   copies one named commit into the isolated workspace. The token never enters that workspace, and
   no browser or agent receives it. The workspace holds none of our credentials and no other
   customer’s data.
4. The code counts as untrusted data. It is used for the assessment and the offer only, and the copy
   is deleted when the request is declined, withdrawn or expires. The customer can withdraw it from
   the portal. A withdrawal or a disabled link stops new reads and discards an assessment in progress.

This read does not approve the project, and we change and deploy nothing on the strength of it. The
maintainer approves the project by sharing the offer. Writing to the repository stays with the
second App. If the maintainer declines this section, onboarding still works with the settings file
alone.

## First trial

Keep the feature off by default and enable it only for trial workspaces and fictional repositories
we control. Verify that GitHub provides the required user permission evidence for the intended
personal and organization repository flows. Exercise setup, default-branch config reads, display,
disconnect, repository removal, suspension and uninstall. Verify that the code cannot be read before
the customer has asked for a hosting offer or after the request has ended, and that the read is
limited to the repository they named. Verify that forged or repeated returns,
cross-workspace links, missing administration rights, stale events and unavailable authorization
all fail closed. Use a disposable repository to confirm the App and its token cannot write and
that the token cannot read a second repository. Customer rollout needs approval after that trial.

[issue]: https://github.com/devantler-tech/business-site/issues/2214
[hosting-epic]: https://github.com/devantler-tech/business-site/issues/2238
[external-broker]: 0020-one-github-token-broker.md#decision
[permissions]: https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/choosing-permissions-for-a-github-app
[setup-url]: https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/about-the-setup-url
[user-installations]: https://docs.github.com/en/rest/apps/installations#list-app-installations-accessible-to-the-user-access-token
[installation-tokens]: https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-an-installation-access-token-for-a-github-app
[revoke-token]: https://docs.github.com/en/rest/apps/installations#revoke-an-installation-access-token
[webhook-validation]: https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries
[installation-events]: https://docs.github.com/en/webhooks/webhook-events-and-payloads#installation_repositories
