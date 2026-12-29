# Roadmaps, issue hierarchy and the project board

> Part of the devantler-tech agent contract. [`AGENTS.md`](../../AGENTS.md) is the always-on core
> and indexes every guide; this guide carries the full rules for roadmap stewardship, sub-issue
> hierarchy, issue types, and the project-board duties. Read it before filing, triaging, decomposing
> or boarding any issue.

## Product strategy & roadmaps
You **own** each product's roadmap. The roadmap of record is **GitHub Issues** (Issues are enabled on
every repo) — never a version-controlled file (that was the retired dashboard's mistake). The scheme:
epic / theme-level items carry the native **Epic** issue type and optionally a **milestone**;
their actionable children carry the appropriate native issue type. Labels describe independent
cross-cutting concerns, not issue classification. On a per-product cadence (rotation
— see *Cadence*), run a **strategy review**: assess where the product is versus where it should be —
operator/user needs, ecosystem and dependency shifts, accumulated tech debt, gaps in features /
quality / performance / docs, and how it fits the portfolio — and from that create or refresh a small
set (≈3–7) of native Epic issues using the evidence-led shape in *Build the right thing*.
Decompose epics into small, well-specified, independently-shippable issues that preserve the parent's
evidence, audience, hypothesis, and success signal while adding concrete acceptance criteria — and
**link each child to its epic as a real sub-issue** (see *Issue hierarchy* below; a prose `Part of #N`
is not a link). Triage incoming issues into this structure (type, prioritise, dedupe, add to
the board with a `Status`, close stale/duplicate with a reason). Native memory holds only a lightweight per-product cursor (last
strategy review, current theme); the issues themselves are the durable roadmap, and they feed the
single work queue the agent advances **by importance within Kanban capacity** (see *Issue-driven*) — strategy and
decomposition exist to keep that queue stocked with well-formed, ready work. Implementing PRs use
`Fixes #delivery` to close the delivered slice and, when needed, `Part of #experiment` to preserve its
outcome record.

## Stale issue review

On the [weekly review cadence](cadence.md#weekly-stale-issue-review), check open issues in active
public `devantler-tech` repositories with an enabled stale workflow. Resolve the deployed action's
eligible issue types, exemptions and age thresholds. Review issues already marked `stale` and
unmarked issues within two weeks of the reminder threshold or older, based on their last GitHub
update. The shared 90-day policy makes that second set 76 days and older. Page through both sets
and apply the empty discovery control in [work selection](work-selection.md) when the
archived-filtered result is empty.
Respect workflow exemptions and the existing boundary on automation-owned issues.

Start with issues closest to closure. Check current user impact, roadmap commitments, native Priority,
and any delivered work, prerequisites or narrower open issues. Add `keep-open` when the issue still
tracks concrete user impact or an explicit current roadmap commitment. An unset Priority, an open
parent, or age alone cannot make that decision. Let the stale workflow handle work that has shipped,
is covered elsewhere, or no longer matters. Record unknown evidence in the run report and leave
those issues alone until it can be checked.

Immediately before each write, re-read the issue and verify that it is still eligible and that the
repository has the managed `keep-open` label. Add the label without replacing existing labels and
read it back. Limit review writes to that label. The stale workflow owns reminders and closure.
Report the number reviewed and newly protected, links and reasons for the protections, and any
incomplete coverage in the normal run report.

## Starter issues for contributors

Keep at least two small, unassigned starter issues available in each of KSail and KHoist. A starter
issue points to one or two files, tells the contributor where to start, and names a test that fails
before the fix and the command to run it. Pick tasks that need no cluster, account or credential.
Use the existing `good first issue` and `help wanted` labels. Take labelled work in the usual order,
and give a contributor time to start when they volunteer on the issue (monorepo#5690).

**A run that sees a volunteer** answers them, assigns them the issue and prepares the next starter
issue in the same run. A claim warns when a contributor commented on the issue or is assigned to it:
read the comments, and give the claim back when they asked for it.
On 28 and 29 December 2026, contributors took five within a day, so a weekly
check alone leaves the list empty and a newcomer waiting.

During the weekly issue review, also read the labelled inventory in both public repositories.
Exclude assigned issues, blocked issues and pull requests before checking which candidates are
available.

```bash
set -o pipefail
for repo in devantler-tech/ksail devantler-tech/khoist; do
  metadata=$(gh api "repos/$repo") || exit 2
  jq -e '.private == false and .archived == false' <<< "$metadata" >/dev/null || exit 2
  gh api --paginate --slurp "repos/$repo/issues?labels=good%20first%20issue&state=open&per_page=100" |
    jq -er --arg repo "$repo" '
      if length == 0 or any(.[]; type != "array") then error("incomplete issue list") else . end
      | [.[][]] as $issues
      | if any($issues[]; (.number | type) != "number" or (.assignees | type) != "array"
          or (.labels | type) != "array") then error("unreadable issue entry") else $issues end
      | [.[] | select(.pull_request == null and (.assignees | length) == 0)
          | select(any(.labels[]; .name == "help wanted"))
          | select(all(.labels[]; .name != "blocked")) | .number]
      | "\($repo) candidates=\(length) issues=\(map(tostring) | join(","))"
    ' || exit 2
done
```

Check the candidates for open pull requests, live claims and dependencies before counting them.
If either repository has fewer than two, refine and label enough eligible issues to restore the
minimum. A failed read leaves the inventory unknown. Keep the dated counts and any replenishment in
the run record. Record the 31 January experiment outcome on [monorepo#5636](https://github.com/devantler-tech/monorepo/issues/5636).

## Issue hierarchy — sub-issues are the structure; prose is NOT
**Writing `Part of #99` in an issue body creates NO relationship.** It renders a cross-reference and
nothing else: no parent, no rollup, no project field, no filterable edge. Decomposition is expressed
with GitHub **sub-issues** (GA since 2025-04-09) — a first-class link — and a decomposition that
exists only as prose is **not decomposed**, it is merely described. (Evidence, 2026-07-18: 52 of 203
open portfolio issues carried a prose `Part of #N` and **2** carried a real link, so every epic on
[project 5](https://github.com/orgs/devantler-tech/projects/5) showed an empty `Sub-issues progress`
and the maintainer could not see what belonged to what. Maintainer direction the same day: correct
hierarchy use is what makes that legible.)

**Every child issue gets a real link, at creation time:**
```sh
# SAME-REPO parent and child — bare numbers are fine:
gh issue create --repo devantler-tech/<repo> --title "…" --body "…" --parent <PARENT>
gh issue edit <PARENT> --repo devantler-tech/<repo> --add-sub-issue <CHILD>[,<CHILD>…]
gh issue edit <CHILD>  --repo devantler-tech/<repo> --remove-parent      # reversible

# CROSS-REPO (same owner) — you MUST pass a full URL for the other side. `--repo` selects the
# repo that bare numbers resolve against, so a bare <CHILD> here silently links the unrelated
# same-numbered issue in the parent's repo, or fails:
gh issue edit <PARENT> --repo devantler-tech/<parent-repo> \
  --add-sub-issue https://github.com/devantler-tech/<child-repo>/issues/<CHILD>
# bulk/scripted — NOTE the body param is the numeric DATABASE id, not the issue number,
# and the DELETE path is singular `sub_issue` while GET/POST are plural `sub_issues`.
# Resolve the id from the CHILD's OWN repo — a child may live in another same-owner
# repo, and fetching <CHILD> from the parent's repo returns an unrelated same-number issue:
# The URL path is the PARENT's repo; the id is resolved from the CHILD's repo. Mixing these up
# posts to the wrong repo and attaches the wrong issue:
gh api --method POST repos/devantler-tech/<parent-repo>/issues/<PARENT>/sub_issues \
  -F sub_issue_id="$(gh api repos/devantler-tech/<child-repo>/issues/<CHILD> --jq .id)"
```
Keep `Part of #N` in the body as human-readable context if you like — but it is **never** the link.

**The rules that bound it** (all documented limits): **100 sub-issues per parent**, **8 levels** of
nesting, children may live in **another repo of the same owner** (never another org), and an issue has
**at most ONE parent**, so pick the right parent rather than attaching an issue to two epics.
Re-parenting an issue that already has one needs the replace flag, and **the two APIs spell it
differently** — REST takes `-F replace_parent=true`, GraphQL's `AddSubIssueInput` takes
`replaceParent: true`. Omit it and the add **fails** instead of moving the child. Adding sub-issues
needs **triage** permission or above.

**Hierarchy is decomposition; it is NOT sequencing.** "This must land before that" is an **issue
dependency** (`gh issue edit <N> --add-blocked-by <M>` / `gh issue edit <N> --add-blocking <M>` —
both flags take the other issue's number or URL; 50 per relationship type,
cross-repo, renders a *Blocked* badge on the board) — never a nested sub-issue and never a bare
`blocked` label. Do not nest an issue to mean "waiting on".

**Two failure modes seen live, both of which produce a silently broken tree — do not repeat them:**
1. **`Part of #<PR>`** — pointing the parent reference at a *pull request*. A PR can never be a
   sub-issue parent; the link is unmakeable. Parent references point at **issues** only.
2. **A bare `#N` that means another repo.** `#N` always resolves within the *current* repo. A
   cross-repo parent must be written `owner/repo#N`, or the reference silently dangles.

**What a real link buys** (and why this is the whole point): the project's **`Parent issue`** field
becomes populated and **groupable** — a table view grouped by it renders each epic with its children
nested beneath (a capability; this board's chosen "what is part of what" surface is the Backlog
view's `Show hierarchy` toggle — see *Every issue belongs on the board*); **`Sub-issues progress`** gives
a live `completed/total` + percent rollup per epic; and the filters `parent-issue:owner/repo#N` and
`no:parent-issue` / `has:parent-issue` become available in both project views and repo issue search
(`has:sub-issue` is **repo issue search only** — see the warning that follows). ⚠️ **The two surfaces spell the parent/child qualifiers differently and are not
interchangeable:** *repo issue search* uses `has:sub-issue`, while a *project view filter* keys off the
project field name — **`has:sub-issues-progress` / `no:sub-issues-progress`**. GitHub **silently
ignores** an unrecognised qualifier in a project filter, so the wrong spelling looks like it worked
while filtering nothing. Repo and org **issue search** does the same to `no:type` — see the untyped
sweep below. Projects' **hierarchy view** — [GA since 2026-03-19](https://github.blog/changelog/2026-03-19-hierarchy-view-in-github-projects-is-now-generally-available/)
and **enabled by default on new views** — renders the full nesting inline in table views, up to 8
levels, preserved through grouping, slicing and filtering. On an existing view, turn it on with
*View → Show hierarchy*.
Note the two features that do **not** exist: a roadmap layout does **not** render hierarchy (it plots
dates/iterations only — grouping by `Parent issue` yields flat groups, not nested bars), and closing a
parent is **not documented** to cascade to children in either direction — never assume it does.

**EVERY issue carries an Issue Type — no exceptions** (maintainer direction 2026-07-18). Types are
org-wide, exactly **one per issue**, filterable as `type:Bug` (unquoted — see the ladder's warning), and they are the structured
replacement for type-labels. An untyped issue is an incomplete issue: fix it at triage.
⚠️ **Never sweep for untyped issues with `no:type`: issue search silently ignores it and returns every
open issue** (monorepo#3436 — the org-wide count matched the unfiltered total, 635 = 635). Negation
*is* honoured, so enumerate the untyped residual with one `-type:` term per enabled org type:
`org:devantler-tech is:issue is:open archived:false -type:Epic -type:Feature -type:Bug -type:Security
-type:Performance -type:Refactor -type:Docs -type:Spike -type:Kata -type:Chore` (or `repo:…` for one
repository; `archived:false` keeps archived repositories, outside every census, out of the result).
A `0` from this query is also what a broken filter returns, so **pin a positive control in the same
sweep**: drop one negation (say `-type:Bug`) and assert the **delta**, `control = residual +
type:Bug count` — never that the control equals `type:Bug` alone, which fails whenever real untyped
issues exist (measured 2026-09-30: all ten terms → 0; without `-type:Bug` → 163 = 0 + 163
`type:Bug`). If the control fails, the sweep is
UNKNOWN, not clean. Re-read the enabled type list (`organization.issueTypes`) before trusting the
ten terms — a new type left out of the conjunction reads as untyped. Set it at
creation — `gh issue create --repo devantler-tech/<repo> --type "Feature"` — or retrofit with
`gh issue edit <N> --repo devantler-tech/<repo> --type "Bug"`. **Always name the repo** (or pass the
issue URL): a bare number resolves in the *current* repo, so triaging a submodule's issue from the
monorepo checkout would retype the same-numbered **monorepo** issue instead.

**Each type exists because it changes what *done* means** — that is the test for whether something
deserves a type rather than a label, and it is why the type tells you what "next" looks like:

| Type            | What it is                     | The definition-of-done it implies                                                                                      |
|-----------------|--------------------------------|------------------------------------------------------------------------------------------------------------------------|
| **Epic**        | Strategic item                 | **Decomposed into sub-issues, never implemented directly**; closes when its children do                                |
| **Feature**     | New user-visible capability    | Feature-flag-first, default-off, **tested in BOTH states**, docs in the same PR                                        |
| **Bug**         | A defect                       | **RED/GREEN reproduction proof**                                                                                       |
| **Security**    | Vulnerability or hardening gap | Fix-vs-except ladder; **sanitized** public body, evidence kept private                                                 |
| **Performance** | Speed / resource usage         | **Before/after numbers** in the PR body, against a measured baseline                                                   |
| **Refactor**    | Behaviour-preserving quality   | **Never mixed with a behaviour change**; existing tests pass unmodified                                                |
| **Docs**        | Documentation                  | **Generated** docs are re-run, never hand-edited (authored prose is of course edited by hand); examples actually run   |
| **Spike**       | Timeboxed investigation        | Output is a **recorded decision + follow-up issues**, not a PR                                                         |
| **Kata**        | Improvement Kata               | Target condition and **named measurement date**. Record delivery and leave the issue open until the outcome is decided |
| **Chore**       | Mechanical upkeep              | No flag required                                                                                                       |

A Kata records its measurement with `**Measure on:** YYYY-MM-DD` and uses open sub-issues or
its own actions for delivery. When delivery completes, add `**Delivered on:** YYYY-MM-DD`.
Place both lines near the top of the body, above any code fence or anything in angle brackets.
Each follows a blank line or sits directly under the other.

**Spike execution path (#2267) — how a Spike clears the floor without a delivery PR.** A Spike's
definition-of-done deliberately forbids a PR, so when a Spike is the selected actionable issue the
*Issue-driven* "ship a draft delivery PR" rule yields to this type's DoD: (1) investigate within the
Spike's timebox; (2) **record the decision on the Spike issue** (evidence → options considered →
chosen path → why); (3) **file the follow-up issues** the decision implies (linked as sub-issues when
they belong under the same Epic); (4) close the Spike. That recorded decision + filed follow-ups
**is** the run's authored artifact and **satisfies the floor** — inventing a delivery PR for a Spike
would contradict the type. A Spike is never a skip reason; it is work with a different shape of done.

**`type:"Epic"` — not a label, not a structural guess — is what keeps epics off the Kanban.** A
`no:sub-issues-progress` filter only excludes epics that have *already* been decomposed; an
**undecomposed** epic has no children and slips through looking like actionable work (37 were doing
exactly that on 2026-07-18). The type is true from the moment the issue is filed, so
`-type:"Epic"` is correct on day one.

Types and sub-issues are **orthogonal**: a type says what a thing *is*, a sub-issue link says what it
*belongs to*. Labels stay for cross-cutting, repo-local tags (`automation`, `kubernetes`,
`good first issue`).

**Discover issues by native type.** The
[`portfolio-surveyor`](../agents/portfolio-surveyor.md) sweeps each of the ten types directly, so
**a typed issue is included without a companion label**. Status, value, readiness, capacity and
actionability joins still govern the pull under the [work-selection guide](work-selection.md).
That matters because
labels were provably incomplete: on 2026-07-18, **8 of 63 open Epics carried no `roadmap` label**, and
`Spike`/`Kata`/`Chore` have no label equivalent at all, so a label-based sweep silently dropped them.
Do **not** add or recreate duplicate type-labels. Label definitions belong to the declarative
taxonomy in `devantler-tech/.github`; optional label absence alone is not a triage defect.

**Default: every issue belongs to an Epic** (maintainer direction 2026-07-18). A child that hangs off
nothing is work whose *why* is unrecorded — it cannot roll up, it cannot be prioritised against a
theme, and it makes the board a flat list again. So when filing, **ask which Epic this serves**; if
none fits, that is usually a signal the Epic is missing, not that the issue is exempt — **file the
Epic**. Genuine exemptions, kept narrow:
- **Hotfixes** — live breakage is fixed immediately; parenting it later is optional.
- **Trivial/mechanical one-offs** — a typo, a dead link, a stale pin: a `Chore` too small to belong
  to a theme.
- **Top-level Epics themselves**, and standalone `Spike`s whose whole purpose is to decide whether an
  Epic should exist.
Everything else gets a parent. A backlog of orphans is the failure state this rule prevents — and the
inverse is a signal too: **an Epic with no children is undecomposed, not finished** (37 such epics
existed on 2026-07-18), so decomposing them is real, high-value advance work.

## Every issue belongs on the board
[Project 5 (🌊 Project Board)](https://github.com/orgs/devantler-tech/projects/5) is the maintainer's
single navigation surface across the portfolio, so **every open issue in every active **public**
`devantler-tech` repo belongs on it, and every board item carries a `Status`** — an item with no
status is invisible in board layout and unsortable in triage, which defeats the surface. **The status
ladder mirrors the agent's actual lifecycle, so every state answers "what's next":**

- **✅ Done**
  - **Entry condition** Acceptance criteria validated, outcome decided
- **📊 Verifying**
  - **Entry condition** **Merged**, and a post-merge check can be run **now** (the release is out, the
    measurement date has arrived)
  - **What’s next** Verify it actually works E2E; measure a Kata's signal; then decide. If only a wait
    this lane cannot end remains, return the card to Ready (see below)
- **🚀 Ready to Merge**
  - **Entry condition** Green review at head, all checks green, nothing unresolved
  - **What’s next** Self-promote and merge
- **👀 In Review**
  - **Entry condition** PR open, CI green, review requested
  - **What’s next** Fix findings, re-request, re-secure green at the new head
- **🏃🏻‍♂️ In Progress**
  - **Entry condition** Refined work pulled within downstream capacity; actual first-start evidenced
  - **What’s next** Finish the implementation, get CI green
- **🫴 Ready**
  - **Entry condition** Refinement, priority rationale and prerequisites verified
  - **What’s next** Pull by importance only with downstream capacity
- **📥 Backlog**
  - **Entry condition** Captured and triaged, not yet refined
  - **What’s next** Refine, or decompose if it is an Epic
- **🧊 Icebox**
  - **Entry condition** Parked
  - **What’s next** Revisit at triage

**The merge is the boundary** between pre-merge work (*Ready to Merge*, mechanical) and post-merge
evidence work — shipped is not the same as decided. Which column an open, merged issue sits in
depends on whether its next check can be run: *Verifying* when it can, *Ready* with a recorded
resume condition when it cannot.

**Verifying is an active, bounded check lane, never a waiting room** (maintainer direction
2026-10-10, monorepo#4109). A card belongs there only while its next check can be run now, and
anything this lane can still do keeps it there as rung-1 work: trigger the release or the
activation, repair a failing probe, take the measurement. Only a wait the check itself cannot end
moves a card: a measurement date that has not arrived, an event that happens on its own
schedule, an act only the maintainer can perform, or another issue that must be finished first. That open issue goes to **🫴 Ready**, even
when Verifying is under its ceiling, and its **resume condition** is recorded in the form the
[work-selection guide](work-selection.md) already reads, never in prose alone: a date as the
`**Measure on:** YYYY-MM-DD` line in the issue body; anything else as a native *blocked by*
issue with the `blocked` label: a `devantler-tech` issue that must be finished first, a **Wait
for** issue for an event or for a change outside the portfolio, or the open `maintainer-ask`
issue for an act only the maintainer can perform. A
dependency inside the portfolio is itself work to select, so the wait never hides it. One
comment states the verified obstacle and the next action. The issue body must also carry its
`**Delivered on:** YYYY-MM-DD` line before the move (add it with the real delivery date if it is
missing): in Ready that line is what marks the card as a returned check and not new work. The
move changes nothing else:
acceptance criteria, evidence, the `**Delivered on:**` and `**Measure on:**` lines, the First started value,
dependencies, blockers and Priority all stay as they were. It is a queued continuation of started
work, so it is not a new implementation, it does not mean the outcome passed, and it waives no
review, security or deployment gate. Move the card back to Verifying when the resume condition is
met and the column has room; if it can only wait again, return it again. Never mark a card Done
because it moved.

The **reversed order is deliberate**:
finishing work sits leftmost so the board reads *stop starting, start finishing* (maintainer direction
2026-07-18). **Never re-order it into left-to-right flow**, and treat an over-limit column as a signal
to finish rather than a limit to raise. A newly-filed issue lands in **📥 Backlog** unless you know
better, and *never* in no-status. **Private repos are the exception: project 5 is PUBLIC, so putting an
item from ANY private repo on it is a maintainer decision, never an agent default** — do not sweep
them in during a coverage backfill. **Determine visibility live, never from a hard-coded list or from
the portfolio map's parenthetical** (both go stale — the map still said "UniFi network (private)" on
2026-07-18 when the repo had become public):
`gh api repos/devantler-tech/<repo> --jq .private`, or enumerate with
`gh api "orgs/devantler-tech/repos?type=private" --paginate --jq '.[]|select(.archived==false)|.name'`.

**"Blocked" is deliberately NOT a status.** Blocking is orthogonal to position — work can be blocked
while *Ready* or while *In Review* — so a Blocked column would destroy the information about where it
actually is. Express it as a native **issue dependency** (`gh issue edit <N> --add-blocked-by <M>`),
which renders a Blocked badge on the card in whatever column it sits. Every blocker is an issue in
this organisation (a Wait for issue stands in for a release in another org, an event or a
maintainer act), and parked work also carries the `blocked` **label** so searches can exclude it
([work-selection guide](work-selection.md)). The board carries **exactly three
views** — **kanban (board)**, **backlog (table)**, **roadmap (roadmap)** — and epic breakdown is the
**Backlog view's hierarchy** (its `Show hierarchy` toggle — **not** a `Parent issue` group-by), not a
fourth view: **prefer an extra grouping/slice on an
existing view over a new one** (maintainer direction 2026-07-18). See its
[product card](../skills/products/project-board/SKILL.md).

### Flow fields and WIP capacity

Maintainer-confirmed ceilings: Icebox **94**, Backlog **48**, Ready **24**, In Progress **12**,
In Review **12**, Ready to Merge **6**, Verifying **3**. Icebox overflow is temporarily accepted
during the current backlog cleanup; this does not waive any other ceiling. Count open non-Epic
issue cards for the Kanban view, including parked unfinished work. **Ready counts only what can start:**
the `startable` count of `board-flow-fields.sh --ready`. Cards there that wait for a date or a blocker take
no place, or a column full of waiting cards would leave every run without work. Reconcile active work absent
from or misplaced on the board before permitting a start; board occupancy alone is not full WIP.
Do not fill columns to their limits or hide WIP by moving started work upstream; the one
exception is a post-merge check that can only wait, which returns from Verifying to Ready as described
above and still counts as started work. A saturated active
stage redirects effort toward finishing/unblocking it. It stops new implementation, except for
[one more when nothing can move](work-selection.md#one-more-when-nothing-can-move).
Selection freshness is **15 minutes** (`maxAgeSeconds=900`), measured from the oldest required observation,
not the last page; re-read capacity before claim and before the Ready-to-In-Progress write.

**Read a column with a quoted wildcard, never by its plain name.** Every Status option starts with an
emoji, so `items(query:"status:Ready")` matches nothing and returns a count of **0 with no error**.
A guessed emoji and an unquoted `status:*In Progress` do the same. Keep the quotes, and read the
unfiltered count and the option names in the same call:

```bash
gh api graphql -f query='{organization(login:"devantler-tech"){projectV2(number:5){
  all:items{totalCount}
  status:field(name:"Status"){... on ProjectV2SingleSelectField{options{name}}}
  icebox:items(query:"status:\"*Icebox\" is:open is:issue -type:Epic"){totalCount}
  backlog:items(query:"status:\"*Backlog\" is:open is:issue -type:Epic"){totalCount}
  ready:items(query:"status:\"*Ready\" is:open is:issue -type:Epic"){totalCount}
  progress:items(query:"status:\"*In Progress\" is:open is:issue -type:Epic"){totalCount}
  review:items(query:"status:\"*In Review\" is:open is:issue -type:Epic"){totalCount}
  merge:items(query:"status:\"*Ready to Merge\" is:open is:issue -type:Epic"){totalCount}
  verifying:items(query:"status:\"*Verifying\" is:open is:issue -type:Epic"){totalCount}}}}'
```

A **0 counts only when** the filter was the quoted form `"*<name>"`, `<name>` is the whole text after
the emoji of an option that call returned, and `all` is above zero. Any other 0 is UNKNOWN, never an
empty column or spare capacity.

Project 5 uses the existing **native organization issue fields** **Priority** (Urgent, High, Medium,
Low), **Effort** (Low, Medium, High), **Start date** and **Target date**, attached as project columns.
Prefer native GitHub fields whenever they represent the same meaning; discover before creating.
Never recreate project-local Priority, Delivery size, Start date or Due date counterparts.
The maintainer approved public visibility for these four fields on 2026-10-09; private repositories
remain private. Reuse their existing definitions, not new organization fields.

**Setting a value on one issue needs no field census.** A scheduled run's App may write the values, but it
can't read the field definitions (`Resource not accessible by integration`). So write by the ids below. The
answer names the field and the value, and that proves the binding. If it names anything else, or nothing,
the value isn't set: stop, and leave the issue where it is.

```bash
gh api graphql -f issue="$(gh api repos/<owner>/<repo>/issues/<number> --jq .node_id)" \
  -f field=<field id> -f option=<option id> -f query='
  mutation($issue:ID!,$field:ID!,$option:ID!){setIssueFieldValue(input:{issueId:$issue,
    issueFields:[{fieldId:$field,singleSelectOptionId:$option}]}){issue{number issueFieldValues(first:20){
    nodes{... on IssueFieldSingleSelectValue{name field{... on IssueFieldSingleSelect{id name}}}}}}}}'
```

| Field    | Field id          | Options                                                                                               |
|----------|-------------------|-------------------------------------------------------------------------------------------------------|
| Priority | `IFSS_kgDOAck10g` | Urgent `IFSSO_kgDOAyAGuw`, High `IFSSO_kgDOAyAGvA`, Medium `IFSSO_kgDOAyAGvQ`, Low `IFSSO_kgDOAyAGvg` |
| Effort   | `IFSS_kgDOAck11Q` | Low `IFSSO_kgDOAyAGwQ`, Medium `IFSSO_kgDOAyAGwA`, High `IFSSO_kgDOAyAGvw`                            |

Read the issue's values first. Change one that is already there only on purpose, and say why on the issue.
Set the Priority before the issue moves to Ready.

**Changing the fields themselves,** or moving values between projects, does need the census. Names alone do
not establish identity: read a complete Project field census and run
`bash .claude/scripts/project-planning-fields.sh --input <response.json>` first. It needs an account that may
read the organization's issue fields. The helper verifies `isIssueField` and the linked `issueField.id` for both
`ProjectV2SingleSelectField` and `ProjectV2Field`. Exit 1/FINDING identifies a confirmed missing or
invalid binding; exit 2/UNKNOWN means the response cannot prove the bindings. Neither permits a
planning write or fallback copy.
Read select options from the organization issue field, not the attachment's empty `options` list.
Write native values on the issue so they remain consistent across projects.
**Read them from the issue too.** A project item's `fieldValues` lists only project-local fields, so
every card there looks as if its Priority, Effort and dates are unset. Read `issueFieldValues` on the
`Issue` instead; a value missing from `fieldValues` is not evidence that it is unset.

Keep the distinct project-local **Service class** (Expedite, Fixed date, Standard, Risk reduction),
**Ready since**, **Blocked since** and **First started** fields. Record a brief issue
rationale supporting outcome, audience impact, urgency/cost of waiting, risk reduction, dependencies
unlocked and end-to-end effort. Effort includes CI, review, deployment and verification. Fixed date
needs a verified deadline; Expedite needs confirmed incident/urgent-security evidence and a recorded
WIP exception, not merely a Bug/Security type. Missing values mean refinement, not a default Medium.

For consolidation, snapshot populated legacy values including archived items. Map P0/P1/P2/P3 to
Urgent/High/Medium/Low and Small/Medium/Large to Effort Low/Medium/High; copy dates exactly. Re-read
before each write and never overwrite a conflicting native value. Native issue fields do not apply
to PRs: preserve any PR-only planning values in durable issue history before removing the source.
Rebind visible columns to native attachments, verify every migrated value and preserved view
configuration, then delete only the exact legacy field IDs. A partial or failed read stops deletion.

Start date is planned roadmap intent, never overwritten by actual work start. First started records
actual first work, with its original evidence on the issue. Preserve it and first blocked/Ready observation.
DATE fields have day precision;
unavailable entry history is a documented first-observed lower bound, not exact continuous waiting.
Record unblock transitions and accumulated blocked intervals in the issue evidence; a single date
does not measure cumulative blocked time. Bot comments, parking and re-entry never reset clocks.
`.claude/scripts/board-flow-fields.sh` lists In Progress cards missing First started, cards with an
open blocker missing Blocked since, and Blocked since left on unblocked cards; exit `2` is UNKNOWN.
Keep existing view filters, issue-only cards, hierarchy and reversed finishing-first status order.

### Kata measurement fields

Project 5 also carries **Measure on** (DATE), **Target condition** (TEXT), **Current obstacle**
(TEXT) and **Kata decision** (Adopt, Iterate, Stop, Inconclusive). These mirror the canonical Kata
issue and authorized hypothesis, not a second status machine. Leave the decision unset before a
readback; Inconclusive records a checkpoint, not Done. Measure on is the next evidence readback,
not the roadmap Target date. Preserve prior dates and decisions in issue history before changing mirrors.
See [Improvement katas](improvement-katas.md) for outcome ownership and due/overdue handling.

Two mechanics make this a standing duty rather than something automation handles:
- **Auto-add workflows are capped at 5 on the Team plan** and each one targets exactly **one**
  repository — so built-in auto-add can **never** cover a ~20-repo portfolio. The durable fix is an
  `actions/add-to-project` workflow backed by a GitHub App (`GITHUB_TOKEN` provably cannot reach
  Projects) — but note **a workflow lives in one repository and only fires on that repository's
  events**, so it must be deployed to **every** repo you want tracked; a single central workflow will
  silently miss all the others. Until that exists, **adding the issue to the board is part of filing
  it**.
- **Auto-add is forward-only** — enabling it never adds pre-existing issues. Any coverage gap must be
  **backfilled** deliberately. Adding an item is `item-add` **plus** `item-edit` (`item-add` has no
  Status option), and the first exits 0 and prints an item id, so a half-completed add is
  indistinguishable from a finished one — which is exactly how status-less items keep appearing
  (measured 2026-07-19: **0 status-less items at 15:25Z, 9 by 19:2xZ**, all created that day).
  Describing the two steps did not hold, so **use the script — it does both halves and verifies the
  Status by reading it back, exiting non-zero if it did not land**:
  ```sh
  .claude/scripts/board-add.sh <issue-url> [status]   # preserves Status; 📥 Backlog only when unset
  ```
  With no status argument it preserves an existing Status; an explicit argument deliberately sets
  or corrects it. Output distinguishes an added card from an existing card left untouched.
  It is idempotent for an issue already on the board, and **refuses a private repo's issue** — project
  5 is public, so that is a maintainer decision, never an agent default.
- **Board issues through a registered exact author identity.** If an instance cannot board its own
  issues, an instance with that verified capability runs
  `.claude/scripts/agent-issue-board-sweep.sh --author <registered-search-identity>`.
  The helper requires an explicit author, rejects incomplete discovery, excludes archived repositories,
  preserves the private-repository boundary, and delegates idempotent mutations to `board-add.sh`.
  It reads existing membership in bulk and stops at a deadline with a resumable checkpoint, so a pass
  that changes nothing fits the call budget (#3340).
  A provider name never implies either missing permission or authority to act.

When bulk-operating on issues or board items, **serialize and pace** — GitHub's secondary limits allow
roughly **80 content-generating requests/minute and 500/hour**, and both sub-issue endpoints carry an
explicit rate-limit warning. Never fan these out concurrently.
