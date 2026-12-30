---
name: maintain-business-site
description: Repository instructions and private handbook access for the business site
---

# Maintain: Devantler Tech business site

Read the private handbook with the commands below.

```sh
gh api repos/devantler-tech/handbook/contents/README.md -H 'Accept: application/vnd.github.raw'
gh api repos/devantler-tech/handbook/contents/growth/posts.md -H 'Accept: application/vnd.github.raw'
gh api repos/devantler-tech/handbook/contents/growth/site-publishing.md -H 'Accept: application/vnd.github.raw'
gh api repos/devantler-tech/handbook/contents/growth/publishing.md -H 'Accept: application/vnd.github.raw'
gh api repos/devantler-tech/handbook/contents/work/choosing-work-3.md -H 'Accept: application/vnd.github.raw'
gh api repos/devantler-tech/handbook/contents/customers/delivering-a-website.md -H 'Accept: application/vnd.github.raw'
```

If a read fails, is incomplete or comes back empty, fix only breakage and finish your own open pull requests.
Start no new work, do no client, sales, publishing or spending work, and say so in the run report.

[Repository checks and safety](maintenance.md)
