# ADR 0023: KWindow client architecture

Status: Proposed, pending two small trials.

Date: 2026-12-28

Issue: [#5699][issue]

KWindow lets the maintainer ask an agent a question, draft an issue with it, see work that needs
attention, and follow the result on a Mac or iPhone. Everything about the work goes through GitHub.
Questions go directly to one agent that can only read and answer. [Scope decision][scope]

## 1. Connection

### The work: GitHub

Read and write issues, replies, reviews and the project board through GitHub's API. The same rules
apply whether an item came from KWindow or from GitHub's own app, and the working agents find a new
issue in their next scheduled run.

KWindow shows short summaries and takes short replies. For a whole discussion, a review or code it
opens the item in GitHub's app or in the browser.

If a request to create an issue or comment ends without a response, refresh the issue or recent
activity so the user can see whether it was recorded before choosing to retry.

### Questions: A2A

Send questions over the [Agent2Agent (A2A) protocol][a2a] to the documented [kagent v1.1.1 A2A
gateway][gateway]. The gateway already keeps the conversation, streams the answer and lets a client
return to it. Keep the client on the public protocol so another compatible server can serve the
same interface.

One agent answers. It can read, and it has no access that changes anything or starts another agent
([platform#8944][answering-agent]). The limit is on the server, so it also holds for somebody who
uses the sign-in without the app.

**The gateway doesn't limit a user to one agent by itself.** The released controller checks who
signed in. After that, its default authorizer allows a user every agent. [Authorization
default][oidc] The limit therefore belongs in front of the gateway: an address of its own for
KWindow that forwards one path, the answering agent's `/agents/{namespace}/{name}`, and refuses
everything else. That is enough for HTTP because the gateway takes the agent from the path, refuses
a request whose tenant names another agent, and checks that each conversation belongs to the agent
in the path. [Routing rules][gateway-routing] Three conditions have to hold:

- the devices can't reach the controller in any other way, including its gRPC port
- the path is matched exactly, after it has been normalized, and only the paths below it that
  A2A needs pass too
- the token is made for this address, so that kagent's own web page refuses it and this address
  refuses that page's token

After a disconnect, retrieve the known task and subscribe again. Replace the local view with the
current task. If the first response is lost, send the same message ID again within the gateway's
documented retry contract. After an unclear reply to an existing task, retrieve its state before
offering a retry. [Reconnect and retry behavior][reconnect]

### Drafting an issue

The same agent writes the draft as text in the conversation: title, text, repository, type and
priority. The app shows it in fields that can be changed, and files it on GitHub under the
maintainer's name after a click. The agent has no write access to GitHub, and nothing is filed
without the click. Treat the draft as untrusted text: show the repository clearly, and never file
or open anything because the text asks for it.

KWindow never drafts pull requests or writes code.

## 2. Sign-in and attribution

Each device has two sign-ins, one for GitHub and one for questions. Both open the provider's own
page in the system browser and keep their tokens in the device's Keychain. The app holds no secret,
and automation credentials stay off both devices.

### GitHub

Try a GitHub App user access token obtained through GitHub's device authorization flow. It needs
only the public client ID and no server. Store the expiring access and refresh tokens in the
Keychain. [Device authorization][github-device] · [Token refresh][github-refresh]

Use a separate private GitHub App registration for each device in the single-maintainer trial. This
takes two registrations but gives each device a separately revocable authorization in GitHub
settings. GitHub revokes all tokens belonging to the selected app authorization. Verify that
revoking the lost device's app stops its existing token and leaves the other device signed in.
[Revoking GitHub App authorization][github-revocation]

Install each app on the repositories the maintainer selects. The first version needs issue write
access and read access to pull requests and the organization project. GitHub records the signed-in
person as the author of an issue or comment created with such a token. The agents still check that
author against the registered maintainer account, so an issue somebody else creates doesn't pass as
one from the app. [User attribution and least privilege][github-apps] · [Project item
permissions][github-projects]

### Questions

Use the existing identity provider with Authorization Code and Proof Key for Code Exchange, a
public native client and a grant for each device. [OAuth for native apps][native-oauth] The proxy
in front of the gateway validates the token's signature, issuer, audience and expiry, because the
controller reads the claims without checking the signature. [Controller identity][oidc] Admit only
the maintainer's identity there.

Use short-lived access tokens. Revoking a refresh token can leave an issued access token usable
until it expires, so the token's lifetime is the longest time a lost device can still ask.
[OAuth token revocation][revocation]

## 3. Notifications

Use GitHub's own notifications for issue replies and reviews. Verify lock-screen preview settings
on the trial phone. An answer to a question appears in the app while it is open.
[GitHub notifications][github-notifications]

## 4. One app or two

Start with a shared Go and web UI in [Wails][wails-license], as used by the [KSail desktop
application][ksail-wails]. Build the Mac shell first. Choose a pinned release with documented [iOS
support][wails-ios] and prove an empty shell, both browser sign-ins and Keychain storage before
sharing the UI code on iPhone. Keep the GitHub and A2A clients independent of the window so a Swift
shell remains an option if the mobile bridge falls short.

## 5. Costs

Use the existing GitHub account, agent subscriptions and Mac toolchain. Xcode's simulator and
Personal Team development can cover initial trials. TestFlight and App Store distribution require
Apple Developer Program enrollment, and only the iPhone needs it. Defer that commitment until the
mobile trial shows a need and the maintainer approves it. [Apple developer account
options][apple-account]

## 6. Watching work and feedback

Use GitHub's board ordering for upcoming work, linked reviews for progress, and merged pull
requests or closed issues for results. Show the original feedback and link to a response or reviewed
change when one exists. Scheduled runs are represented by their GitHub work.

Refresh on entry, foreground return and user request. Share results across views and use conditional
requests where the endpoint supports them. Respect the remaining quota and reset or retry
instructions from GitHub, and show when the displayed data was last refreshed. User tokens share the
signed-in person's API allowance. The agents' own GitHub Apps have allowances of their own.
[GitHub REST guidance][github-rest] · [User rate limits][github-limits]

## Trial and decision

Record the pinned versions and safe results of both trials on [#5699][issue].

**GitHub,** with a dedicated test repository and the maintainer's approved sign-in:

- Sign in on the Mac and iPhone. Create a test issue, read a reply and verify the issue author as
  returned by GitHub. Open a pull request and the board with the proposed permissions.
- Revoke one device's app authorization in GitHub settings. Verify when its current access token
  stops working and that the second device still reads the issue.
- Record requests from starting the app, resuming it and refreshing a changed or unchanged issue
  list. Check the displayed freshness, keyboard and VoiceOver controls, and phone notification
  previews.

**Questions,** with two test agents that hold no credentials and an address that forwards one of
them:

- Ask the first agent a question and read the answer while it is written. Record the time to the
  first word, with the agent already running and with the agent starting first. Disconnect, return
  to the same task and check that the answer is complete.
- With the same sign-in and without the app, ask the second agent. Try its path, its name as the
  tenant, an encoded form of the path, and a conversation that belongs to it. Each is refused.
- Check that another account is refused. Revoke one device and record when its access stops while
  the second one still works.

If one address can't hold the limit, or the first word takes too long to be useful, record what
failed and reconsider that part. Then finish [Mac #5700][mac-issue], [iPhone #5701][phone-issue] and
[platform#8944][answering-agent] with the results.

## Not now

Starting, stopping and steering runs, urgent tasks and approvals. Only the maintainer decides
whether to add them.

[scope]: https://github.com/devantler-tech/monorepo/issues/5697
[answering-agent]: https://github.com/devantler-tech/platform/issues/8944
[a2a]: https://a2a-protocol.org/latest/specification/
[gateway]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/a2a-gateway.md
[gateway-routing]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/a2a-gateway.md#routing-and-execution
[reconnect]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/a2a-gateway.md#reconnect-and-client-behavior
[oidc]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/oidc-proxy-authentication.md
[native-oauth]: https://www.rfc-editor.org/rfc/rfc8252
[revocation]: https://www.rfc-editor.org/rfc/rfc7009
[github-device]: https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-user-access-token-for-a-github-app
[github-refresh]: https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/refreshing-user-access-tokens
[github-revocation]: https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/token-expiration-and-revocation
[github-apps]: https://docs.github.com/en/apps/creating-github-apps/about-creating-github-apps/best-practices-for-creating-a-github-app
[github-projects]: https://docs.github.com/en/rest/projects/items
[github-notifications]: https://docs.github.com/en/subscriptions-and-notifications/get-started/configuring-notifications
[github-rest]: https://docs.github.com/en/rest/using-the-rest-api/best-practices-for-using-the-rest-api
[github-limits]: https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api
[ksail-wails]: https://github.com/devantler-tech/ksail/blob/main/go.mod
[wails-ios]: https://wails.io/guides/mobile/ios/
[wails-license]: https://github.com/wailsapp/wails/blob/master/LICENSE
[apple-account]: https://developer.apple.com/help/account/basics/about-your-developer-account
[issue]: https://github.com/devantler-tech/monorepo/issues/5699
[mac-issue]: https://github.com/devantler-tech/monorepo/issues/5700
[phone-issue]: https://github.com/devantler-tech/monorepo/issues/5701
