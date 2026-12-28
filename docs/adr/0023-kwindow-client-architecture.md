# ADR 0023: KWindow client architecture

Status: Proposed, pending a GitHub sign-in trial.

Date: 2026-12-28

Issue: [#5699][issue]

KWindow lets the maintainer ask a question, see work that needs attention, and follow the result on
a Mac or iPhone. The first version uses GitHub for all three jobs. [Scope decision][scope]

## 1. Connection

Create issues and read their replies through GitHub. Use the existing question format so a scheduled
run can answer on the issue. GitHub also supplies pull request reviews, project board state and
links to completed work. The same issue and review rules apply whether an item came from KWindow or
GitHub’s own app.

If a request to create an issue or comment ends without a response, refresh the issue or recent
activity so the user can see whether it was recorded before choosing to retry.

## 2. Sign-in and attribution

Try a GitHub App user access token obtained through GitHub’s device authorization flow. The app
opens GitHub’s own authorization page and waits for GitHub to finish sign-in. The device uses the
public client ID. Store its expiring access and refresh tokens in the device’s Keychain. [Device
authorization][github-device] · [Token refresh][github-refresh]

Use a separate private GitHub App registration for each device in the single-maintainer trial. This
takes two registrations but gives each device a separately revocable authorization in GitHub
settings. GitHub revokes all tokens belonging to the selected app authorization. Verify that
revoking the lost device’s app stops its existing token and leaves the other device signed in.
[Revoking GitHub App authorization][github-revocation]

Install each app on the repositories the maintainer selects. The first version needs issue write
access and read access to pull requests and the organization project. Keep the token bound to the
signed-in GitHub account and use it to create issues or comments on that person’s behalf. Verify
the signed-in user and the author returned by GitHub during the trial. The agent still checks the
issue’s GitHub author against the registered maintainer account. [User attribution and least
privilege][github-apps] · [Project item permissions][github-projects]

## 3. Notifications

Use GitHub’s own notifications for issue replies and reviews. Verify lock-screen preview settings
on the trial phone. [GitHub notifications][github-notifications]

## 4. One app or two

Start with a shared Go and web UI in [Wails][wails-license], as used by the [KSail desktop
application][ksail-wails]. Build the Mac shell first. Choose a pinned release with documented [iOS
support][wails-ios] and prove an empty shell, browser sign-in and Keychain storage before sharing
the UI code on iPhone. Keep the GitHub client independent of the window so a Swift shell remains an
option if the mobile bridge falls short.

## 5. Costs

Use the existing GitHub account and Mac toolchain. Xcode’s simulator and Personal Team development
can cover initial trials. TestFlight and App Store distribution require Apple Developer Program
enrollment. Defer that commitment until the mobile trial shows a need and the maintainer approves
it. [Apple developer account options][apple-account]

## 6. Watching work and feedback

Use GitHub’s board ordering for upcoming work, linked reviews for progress, and merged pull
requests or closed issues for results. Show the original feedback and link to a response or reviewed
change when one exists. Scheduled runs are represented by their GitHub work.

Refresh on entry, foreground return and user request. Share results across views and use conditional
requests where the endpoint supports them. Respect the remaining quota and reset or retry
instructions from GitHub, and show when the displayed data was last refreshed. User tokens share the
signed-in person’s API allowance. [GitHub REST guidance][github-rest] · [User rate
limits][github-limits]

## Trial and decision

Use a dedicated GitHub test repository and the maintainer’s approved sign-in. Record the pinned
client version and safe results on [#5699][issue].

- Sign in on the Mac and iPhone. Create a test question, read a reply and verify the issue author as
  returned by GitHub. Open a pull request and the board with the proposed permissions.
- Revoke one device’s app authorization in GitHub settings. Verify when its current access token
  stops working and that the second device still reads the issue.
- Record requests from starting the app, resuming it and refreshing a changed or unchanged issue
  list. Check the displayed freshness, keyboard and VoiceOver controls, and phone notification
  previews.

Use these results to finish [Mac #5700][mac-issue] and [iPhone #5701][phone-issue].

## Not now

Direct agent conversations, streaming, task approvals and agent-specific push remain future options.
The [earlier gateway design][gateway] records what the protocol can provide. Only the maintainer
decides whether to add direct conversations in a later version.

[scope]: https://github.com/devantler-tech/monorepo/issues/5697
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
[gateway]: https://github.com/kagent-dev/kagent/blob/v1.1.1/docs/architecture/a2a-gateway.md
[issue]: https://github.com/devantler-tech/monorepo/issues/5699
[mac-issue]: https://github.com/devantler-tech/monorepo/issues/5700
[phone-issue]: https://github.com/devantler-tech/monorepo/issues/5701
