# AGENTS.md — portfolio architecture records

The root [AGENTS.md](../AGENTS.md) applies. This directory owns the monorepo's
architecture decisions in `adr/`, numbered `NNNN-title.md`; do not add website source here.
Describe present-state architecture and rationale. Preserve dated ADR records as history.

An ask is an issue in the private `devantler-tech/handbook` labelled `maintainer-ask` and titled
`🙋 Ask: <decision>`, with the sections `### What this is about`, `### Question`, `### Options` (lettered `A`, `B`, …), `### Recommendation` and
`### If unanswered`. Agents file asks through the API. There is deliberately no issue form here: one
local form would hide the organization's shared issue forms in this repository. The rules are in the
[maintainer channels guide](../.claude/guides/maintainer-channels.md).

The former website snapshot has been retired after successful replacement publication and
live source/caller verification under monorepo#3086. Git history retains it for recovery;
this directory holds architecture records, not a second application source tree.

The public website is `applications/business-site`, owned by `devantler-tech/business-site`.
Read that repository's `AGENTS.md` and `docs/AGENTS.md` before editing site content or code.
The [site card](../.claude/skills/products/business-site/SKILL.md) links to the checks and the private posting rules in `growth/posts.md`.
Validate aggregator changes with `.claude/scripts/run-affected-tests.sh`; website validation
uses the source owner's Node 24 production build and focused contracts.
