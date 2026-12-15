# ADR 0021: Every GitHub Actions secret is declared, used and needed

Status: Accepted. The maintainer accepted it on 2026-11-29, and chose External Secrets as the next step
if pushed values become many (decision 7). Amended the same day: the maintainer asked for variables to
be covered (decision 8) and for a way not to apply changes by hand, and chose a reviewed workflow for it
(decision 9). Amended on 2026-12-06 under the maintainer's goal of managing every system declaratively
([#5328](https://github.com/devantler-tech/monorepo/issues/5328)): variable values and their sharing
are declared in Git and applied by Crossplane (decision 10).

Date: 2026-11-29

Issue: [#5244](https://github.com/devantler-tech/monorepo/issues/5244), in the epic
[#5243](https://github.com/devantler-tech/monorepo/issues/5243)

## Context

On 2026-11-29 the maintainer asked whether the organization's GitHub Actions secrets are under
control: "I really only want to keep the secrets around that we use and need for real use cases!"

Secrets are created by hand, in settings pages that no review covers. Three things follow:

- Nothing reports a secret whose last reader is gone, so it stays until someone happens to look.
- An organization secret is easy to share with more repositories than read it. Any workflow in a
  repository that a secret is shared with can read it.
- Most are long-lived, so a leaked copy works until someone revokes it.

A one-time clean-up fixes today's list and nothing after it.

Two things already point the right way. [ADR 0020](0020-one-github-token-broker.md) replaces stored
GitHub App keys with short-lived tokens from the broker. Deploy keys are switched off for the whole
organization. Some providers now accept a workflow's own identity (OIDC), which needs no stored
secret at all.

Recovery puts a limit on all of it. When the cluster or OpenBao is down, the platform is repaired by
a workflow that needs the SOPS key, the Hetzner token, the kubeconfig, the talosconfig and the
WireGuard key. Nothing that runs on the platform may stand between those credentials and that
workflow.

## Decision

1. **Prefer no secret.** A workflow uses, in this order:
   1. its own built-in token;
   2. the provider's workload identity (OIDC);
   3. the token broker, for GitHub access;
   4. a stored secret, only when none of these work.
2. **Every stored secret is declared in one reviewed file,** `.github/actions-secrets.yaml` in
   `devantler-tech/.github`. Creating a secret starts with a pull request there. An entry gives:
   - the name and where it lives (repository, environment, Dependabot or organization);
   - for an organization secret, the exact repositories it is shared with;
   - the readers it exists for: each a workflow, or a Dependabot configuration with a registry entry.
     A reader is a file in the repository that holds or shares the secret, and it names the secret
     itself, also when it passes it on. A shared workflow in another repository is never the reader:
     its caller passes the secret by name, and the caller is the reader. A secret that reaches a
     workflow only through `secrets: inherit` has no reader, so the check fails until the caller
     names it;
   - why it has to be stored, and how to replace it if it is lost.

   The file holds names only, and only names that a file in a public repository already shows. A
   private repository keeps no stored secret. If one ever needs one, where its entry lives and how
   the check reads it are decided then.
3. **A scheduled check compares the file with GitHub,** every day and after each change to the file.
   It fails when:
   - a secret exists that the file does not declare, at any level, in any active repository;
   - a declared secret does not exist;
   - an entry lists no reader, or an organization secret is shared with a repository that has none of
     its own;
   - a repository holds the same name at two levels, so the lower one hides the other from its reader;
   - a listed reader is gone, is a disabled workflow, or no longer reads the name;
   - an organization secret is shared with a repository that is not listed.

   It reports like the other scheduled checks in `devantler-tech/.github`: one tracking issue that
   opens on a failure and closes on the next pass.
   - **Its public output gives counts, never names,** because an undeclared secret's name is not
     public. Run locally, the same script prints the names.
   - **It can only read names.** GitHub's API never returns a secret's value. The check uses two
     tokens. A broker token reads the names of secrets, variables and environments, and has Actions
     read access because GitHub lists a private repository's environments only with it. The required
     broker policy check allows the name permissions in that one policy only. The workflow's own token
     (`contents: read`) reads the declared file, and the readers and their workflow state, which are
     public.
   - It never creates, changes or deletes anything. The maintainer confirms each removal, and another
     workflow applies it (decision 9).
4. **A secret lives as close to its reader as possible.** It is an environment secret when only
   default-branch jobs read it, otherwise a repository secret. An organization secret is for a value
   that two or more repositories read, shared with exactly those. Existing organization secrets are
   first narrowed to their readers, which needs no value. They move to their place when they are
   next rotated, because a move needs the value again.
5. **Recovery credentials stay stored in GitHub,** in the platform's `prod` environment, which only
   jobs on protected branches can read.
   - GitHub does not depend on the cluster or on OpenBao, so they work while both are down.
   - No broker, External Secrets or Crossplane resource writes them, so nothing that runs on the
     platform can change or remove them.
   - They are declared and checked like the rest. The check runs on the broker and pauses with the
     platform, which is fine: recovery never waits for it.
   - Each keeps a documented way back that does not need GitHub: the SOPS key's offline copies, a
     new token from the provider's console, or a new kubeconfig and talosconfig from the rebuild.
   - After a rebuild the maintainer refreshes the kubeconfig and talosconfig by hand, as the runbook
     describes. A stored token that could write secrets would save that step, but it would be more
     dangerous than what it writes, so none is declared.
6. **What moves, one at a time.** Each move is proven by the workflow that uses it, with the old copy
   still in place, and only then is the old copy removed:
   - GitHub App keys: to the broker (#5166, under way).
   - The VS Code Marketplace token: to the Marketplace's
     [Trusted Publishing](https://code.visualstudio.com/api/working-with-extensions/publishing-extension)
     from the release workflow. This one has a date: Azure DevOps retires global personal access
     tokens on 2026-12-01.
   - The registry token that publishes the platform's manifests: to the deploy job's built-in token,
     once the package gives the platform repository's workflows the Write role. Undoing it is a
     one-line revert while the old token is still stored.
   - The rest stay stored. No workload identity was found for the Hetzner and Cloudflare APIs, and
     Docker Hub's needs a Docker organization. Each is looked at again when it is next rotated.
7. **External Secrets is the next step, not the first one.** Pushing a value from OpenBao to GitHub
   gives one place to rotate it. Today it would cover two values: every other stored secret must work
   while the cluster is down or before it exists, so the cluster cannot be its source. It also needs
   one more App with write access to secrets and its key in the cluster, because External Secrets
   takes an App key and not a broker token. It is adopted once more than a few values could use it,
   or once it can use the broker. Its App then reaches only the repositories that receive a value,
   and the declared file stays the list.
8. **Variables are declared and checked like secrets.** A variable is not a credential, but it steers
   workflows. GitHub returns a variable's value together with its name, so the check drops the value
   as it arrives: nothing writes or prints it. A value that is not secret and does not change on its
   own belongs in the workflow instead of a variable.
9. **A reviewed workflow applies the file,** so the maintainer does not. It runs on `main` only, with a
   broker token that no other workflow may have. The maintainer gave both botantler Apps that write
   access on 2026-11-29. The workflow does two things:
   - it deletes a name that the file lists under `remove`, with the day the maintainer confirmed it;
   - it takes an organization secret or variable away from a repository that its entry does not list.

   Everything else stays out of its reach:
   - It never creates, reads or changes a value, and never shares a name with one more repository.
     Creating a credential and entering its value stays with the maintainer.
   - It acts on listed names only, never on everything that is undeclared. A mistake in the file
     cannot remove what the file does not name.
   - It refuses the platform's `prod` environment, so decision 5 holds.
   - It refuses to delete a name that is still declared. It refuses a deletion and narrower sharing
     alike when a workflow may still read the name in a repository that would lose it. To see that, its
     token reads the files of every repository.
   - It refuses more than five changes in one run. One refusal, and nothing at all is changed.
   - The check keeps its own read-only token, so what judges the result cannot change it.
10. **Variable values are declared in Git and applied by Crossplane.** A variable is not a secret, so
    its value can sit in a reviewed file. Each one is a resource in `deploy/actions-variables/` of
    `devantler-tech/.github`, which the platform's GitHub provider keeps as declared, with its value
    and the repositories it is shared with.
    - The names file stays the census, and a test keeps the two in step.
    - Removing a variable takes two releases. The first stops Crossplane from creating it again. The
      second deletes its file and lists the name under `remove`, so the apply workflow deletes it.
    - Crossplane's broker token gains write access to variables at both levels, and nothing for
      secrets. Secrets stay as decisions 7 and 9 say.

## Options compared

| Option                                                           | What it gives                                                                              | Outcome                                                                                                                                                                          |
|------------------------------------------------------------------|--------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| A declared file and a scheduled names-only check                 | Leftovers are reported within a day, every secret is reviewed, and it adds no write access | Chosen                                                                                                                                                                           |
| No file: a secret counts as declared when some workflow reads it | Nothing to maintain                                                                        | Rejected: it misses a secret with a familiar name in the wrong place, records no reason, and cannot say where a secret may be shared                                             |
| Workload identity (OIDC) from the workflow to the provider       | No stored secret                                                                           | Chosen wherever the provider supports it                                                                                                                                         |
| The token broker (ADR 0020)                                      | No stored GitHub credential                                                                | Chosen for GitHub access                                                                                                                                                         |
| Workload identity to OpenBao, which holds the provider's token   | The value lives in one place                                                               | Rejected: it exposes the secret store to the internet, CI stops when OpenBao does, and the workflow still receives the same long-lived value                                     |
| External Secrets pushes values from OpenBao to GitHub            | Values are declared and rotated in one place                                               | Chosen as the next step (decision 7): today it covers two values and costs an App with write access to secrets                                                                   |
| Crossplane's GitHub provider manages each secret                 | Declared beside the repositories it already manages                                        | Rejected: the same limits as External Secrets, its App already reaches every repository, and it can manage an organization secret's repository list only together with its value |
| The organization-level audit log as the check                    | Reports creations                                                                          | Rejected: it shows what changed, not what is unused                                                                                                                              |
| A reviewed workflow applies listed removals and narrower sharing | The maintainer does nothing by hand, and each change is reviewed                           | Chosen (decision 9): it adds write access, which one workflow on `main` can use                                                                                                  |
| Organization admin rights on the login that agents use           | Agents can do all of it                                                                    | Rejected: every session shares that login, so every session could change any secret                                                                                              |
| The check deletes what is undeclared                             | Nothing to list                                                                            | Rejected: a mistake in the file would delete a live credential, and a deleted value cannot be brought back                                                                       |

## Consequences

- A leftover secret fails a check within a day, and so does a secret created without review.
- Retiring a workflow that was a secret's only reader fails the check until the secret's entry, and
  then the secret, are removed too.
- The botantler Apps hold write access to secrets, variables and environments, which only the
  maintainer can grant. GitHub never returns a secret's value to it. The write access could overwrite
  or delete one, so the required broker policy check gives write access to secrets to the apply
  workflow alone, and a change to that workflow, its script or its policy is reviewed first. Write
  access to variables also goes to Crossplane (decision 10), under the same check.
- A removed value cannot be brought back. The refusals of decision 9 are there for that, and each entry
  says how to get a new value before it is ever removed.
- The check does not cover deploy keys or Codespaces. Deploy keys are switched off for the whole
  organization, and switching Codespaces off would cover the rest.
- Rotating a stored secret stays manual. Fewer, narrower secrets is the gain here, not automatic
  rotation.
- The steps, in order:
  1. The file and the check, proven to fail on an undeclared secret.
  2. Organization secrets are narrowed to the repositories that read them.
  3. The Marketplace token moves, then the registry token.
  4. Each secret that stays is moved to its place when it is next rotated.
  5. The check covers variables, and the apply workflow takes over what was done by hand.
  6. Variable values move into Git as Crossplane resources (decision 10). Done on 2026-12-06: both
     existing variables were adopted unchanged (devantler-tech/.github#1112).
