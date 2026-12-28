# ADR 0023: KWindow client architecture

Status: Proposed, pending a disposable-cluster trial.

Date: 2026-12-28

Issue: [#5699](https://github.com/devantler-tech/monorepo/issues/5699)

KWindow gives the maintainer a place to ask an agent a question, see work that needs attention,
and follow the result on a Mac or iPhone. The recommendations below come from the published
interfaces and the existing desktop stack. The trial determines whether they work together.

## 1. Connection

Use the [Agent2Agent (A2A) protocol](https://a2a-protocol.org/latest/specification/) for Ask.
Connect directly to the documented [kagent v1.1.1 A2A gateway][gateway]. Discover capabilities
from the Agent Card and offer only the actions the selected agent supports. Keep the client on
the public protocol so another compatible server can serve the same interface.

The gateway already owns task history, authorization, streaming and the advertised
[human-in-the-loop extension][hitl]. Substrate manages the execution environment. A direct
Substrate integration would require KWindow to rebuild the conversation and approval features.
Use GitHub issues directly for urgent portfolio work and replies to questions posted there.
The existing issue workflow still determines who can claim and act on the work.

After a disconnect, retrieve the known task and subscribe again when supported. Replace the
local view with the current task snapshot. If the opening response is lost, reuse the original
message ID within the gateway's documented creation retry contract. After an ambiguous reply to
an existing task, retrieve its state before offering a retry. The gateway gives no guarantee
that replaying a reply is safe. [Gateway reconnect and retry behavior][reconnect]

## 2. Sign-in

Use the existing identity provider through the operating system browser, with Authorization
Code and Proof Key for Code Exchange. Use a public native client registration and store
per-install grant material in Keychain. Give each signed-in device its own revocable session or
grant. A client ID identifies the application and supplies no proof of device identity. [OAuth for native apps][native-oauth]

Require the proxy to validate the access token's signature, issuer, audience and expiry before
forwarding verified identity to kagent. Use short-lived access tokens and make the verification
layer reject the lost device's session within a measured revocation window. Revoking a refresh
token can still leave an issued access token usable until it expires. Verify that revoking one
device leaves the other signed in. [kagent OIDC proxy][oidc] · [OAuth token revocation][revocation]

Use separate GitHub user authorization for repository operations. Preserve the person's
repository permissions and attribution, and keep automation credentials off both devices.

## 3. Notifications

Start with [GitHub Mobile notifications][github-notifications] for questions posted on issues.
Hide notification previews on the locked screen and verify the OS setting on the trial phone.
For Ask, show pending input in the foreground.

If unanswered Ask prompts need native push, use an opt-in receiver only for tasks started in
the app. kagent's push payload can include task content. The receiver would send generic text
such as “An agent has a question” and an opaque reference. Fetch the question after unlock and
authorization. Keep `auth-required` as a separate user sign-in flow.
[kagent push notifications][kagent-push] · [kagent human-in-the-loop extension][hitl]

## 4. One app or two

Start with a shared Go and web UI in [Wails][wails-license], as used by the
[KSail desktop application][ksail-wails]. Build the Mac shell first. Choose a pinned Wails release
with documented [iOS support][wails-ios] and prove an empty shell, browser sign-in callback and
device storage in the simulator before sharing UI code on iPhone. Keep the transport and task
state independent of the window so a native Swift shell remains an option if the iOS bridge
cannot deliver the required login and interaction.

The existing [kagent web client][kagent-license] is a useful reference for capability and flow.
Its repository is Apache-2.0. Wails is MIT, and a native OAuth library option
[AppAuth-iOS][appauth-license] is Apache-2.0. Use the reviewed upstream packages and keep their
required notices. Keep KWindow's interface independently designed for each device's controls.

## 5. Costs

Use the existing GitHub and agent services and the existing Mac toolchain. Xcode's simulator
and Personal Team development can cover initial trials. TestFlight and App Store distribution
require Apple Developer Program enrollment, and an app-specific push service would add
operating work. Defer those commitments until the mobile trial shows a need and the maintainer
approves. [Apple developer account options][apple-account]

## 6. Watching work and feedback

Read issues, pull requests and the project board through GitHub. Use board ordering for what's
next, linked reviews for progress, and merged pull requests or closed issues for results. Show
“Feedback received” with the original message. Show “Feedback acted on” only with a link to a
response or a reviewed change that addresses it. kagent tasks supply the state of the
signed-in person's Ask conversations. Scheduled runs are represented by their GitHub work.

Refresh on entry, foreground return and user request. Share results between views, use
conditional requests where supported, and back off on limits and errors. Keep the last refresh
visible while the data is stale or the device is offline. [GitHub REST API best practices][github-rest]

## Trial and decision

Use a throwaway kagent cluster, a synthetic agent and two test devices. Record the pinned
versions, Agent Card capabilities and results on [#5699][issue].

- Send a question, see its answer and record time to first output. Disconnect and resume the
  same task, verifying that the visible answer is complete and the request runs once.
- Have the agent ask for input. Answer through the advertised extension and verify that the
  right task resumes. Check that the view distinguishes required input from required sign-in.
- Check that another account cannot read the task. Revoke one test device and record when its
  access stops, including previously issued access tokens. Confirm the second remains signed in.
- Open the Mac and iPhone shells, complete sign-in and verify keyboard, VoiceOver and touch access
  to the question and reply controls. Check the locked phone for private previews.

If the gateway misses a required capability or adds enough delay to interfere with the trial,
record which operation failed and reconsider that part of the design. Update
[Mac #5700][mac-issue] and [iPhone #5701][phone-issue] with the observed results before deciding
what can start.

[gateway]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/a2a-gateway.md
[reconnect]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/a2a-gateway.md#reconnect-and-client-behavior
[hitl]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/human-in-the-loop.md
[oidc]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/oidc-proxy-authentication.md
[kagent-push]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/a2a-push-notifications.md
[native-oauth]: https://www.rfc-editor.org/rfc/rfc8252
[revocation]: https://www.rfc-editor.org/rfc/rfc7009
[github-notifications]: https://docs.github.com/en/subscriptions-and-notifications/get-started/configuring-notifications
[github-rest]: https://docs.github.com/en/rest/using-the-rest-api/best-practices-for-using-the-rest-api
[ksail-wails]: https://github.com/devantler-tech/ksail/blob/main/go.mod
[wails-ios]: https://wails.io/guides/mobile/ios/
[wails-license]: https://github.com/wailsapp/wails/blob/master/LICENSE
[kagent-license]: https://github.com/kagent-dev/kagent/blob/v1.1.1/LICENSE
[appauth-license]: https://github.com/openid/AppAuth-iOS/blob/master/LICENSE
[apple-account]: https://developer.apple.com/help/account/basics/about-your-developer-account
[issue]: https://github.com/devantler-tech/monorepo/issues/5699
[mac-issue]: https://github.com/devantler-tech/monorepo/issues/5700
[phone-issue]: https://github.com/devantler-tech/monorepo/issues/5701
