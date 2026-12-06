# Durable memory and the run report

> Part of the devantler-tech agent contract. [`AGENTS.md`](../../AGENTS.md) is the always-on core
> and indexes every guide; this guide carries the full rules for the native memory stores, their
> size and write rules, the Agent Improver's ledgers and the sibling cross-read. Read it before
> reading or writing memory.

## Durable memory — your native memory + the run report
There are **no** per-repo "Monthly Activity" issues and **no** version-controlled status board (a
dashboard file only duplicated GitHub, went stale between runs, and cost a bookkeeping PR every run).
The bespoke `state.json` that briefly replaced it is **also retired** — it was a custom re-implementation
of a capability the runtime already provides. Durable memory is now one native store plus a surfacing
step:
1. **Your native persistent memory.** Use the runtime's built-in memory — for Claude, the **memory
   tool** (the `/memories` directory; in Claude Code, the project's `memory/` dir with its `MEMORY.md`
   index). **View the runtime's boot memory surface at the start of every run** and treat native
   memory as the single source of truth for
   cross-run orchestration: rotation cursor, per-product `last_worked` / `weekly` / roadmap cursor
   (last strategy review + current theme) / `last_research` (the upstream-research/product-debugging
   cursor — see *Enhancement work*) / `last_value_review`; for the site, blog review/publication/
   refresh and metrics-review cursors; open `needs_attention`, the CI & link investigation caches,
   recent run notes, and self-improvement `learnings`. Keep it **coherent and organised** (a small set
   of well-named topics, not one per fact; prune stale entries); don't let it sprawl.

   **The runtime layouts are deliberately different.** Claude's author-managed project memory uses
   `MEMORY.md` as the boot index plus root topic files. Codex native memory supplies the bounded,
   exactly-`v1` `memory_summary.md` projection at boot; `MEMORY.md` is its searchable registry,
   `raw_memories.md` is an optional temporary consolidation input, and `rollout_summaries/` holds
   detail when any exists. INIT/no-op stores guarantee only the two persistent projections. Search
   those Codex sources on demand — they are runtime-managed evidence, not files to trim merely to
   satisfy a boot-read budget. Update Codex memory only through the runtime's supported
   memory-maintenance path and let it rebuild the projection.

   **Each lane's engineer has ONE memory, whichever of its two entries dispatched the run**
   (monorepo#4117). The engineer starts from two scheduler entries on each runtime (the
   [cadence guide](cadence.md#two-engineer-entries-per-lane) says why), and both are the same
   engineer working the same branch namespace. On Claude nothing needs deciding: both entries run
   in the same project and read the same project memory. On Codex the native projection above is
   one per runtime, so both entries boot from it, but the runtime also gives every automation a
   directory of its own. **The Codex engineer's automation-scoped store is the first entry's,
   `~/.codex/automations/daily-ai-engineer/memory.md`, for both entries.** A
   run dispatched from `agentic-engineer-2` reads and appends to that file exactly as a run of the
   first entry does, and keeps nothing under `automations/agentic-engineer-2/` beyond one line that
   points to it. A second store would split the rotation cursor, `needs_attention`, the run notes
   and the spend ledger between alternating runs, so every other run would act on notes the run
   before it never saw.
   ⚠️ **The two entries' runs overlap by design, so they are two writers of one store.** The
   multi-writer rules below apply between them exactly as between lanes: re-read immediately before
   writing, append, and never rewrite the file from a copy read earlier in the run. One cost is
   known and is not to be worked around: a Codex run that starts while the other entry's run is
   banking memory can find the projection newer than its own dispatch, and the pre-flight guard
   below then ends that run. That is one lost slot, measured once in the 14 days to 2026-10-12, and
   not a lane outage. If it recurs once both entries run, it is evidence about the Codex cadence
   for the maintainer, never a reason to skip the guard.

   For the [stale issue review](cadence.md#weekly-stale-issue-review), the two host Engineers may
   read only `last_stale_issue_review` records from each other's existing native Engineer stores.
   Keep Claude's record in `stale-issue-review.md` in its native project memory and Codex's in its
   shared Engineer automation memory. Each Engineer writes only to its own store.

   **The host stores have a local-only git history** (monorepo#5050). The Claude project memory and
   the Codex automation stores each have a repository whose git directory sits outside the store,
   under `~/.local/state/agent-memory-history/` (`claude-monorepo.git`, `codex-automations.git`),
   so neither runtime sees a `.git` entry. **It never gets a remote**: the stores hold private data,
   and [`.claude/scripts/memory-history.sh`](../scripts/memory-history.sh) refuses any repository
   that has one. **At the end of every run that wrote memory, commit it:**
   `.claude/scripts/memory-history.sh commit --git-dir <git-dir> --message "<lane> <run id>"`. It
   commits only a change, waits briefly for a sibling's commit, and never signs or runs hooks. To see
   or undo a change, use `memory-history.sh git --git-dir <git-dir> -- log|diff|show|restore …`.
   A failed commit is reported in the run report; it never blocks the run. Until this history has
   run a week beside the backup helpers below, keep using them as well.

   **The kagent lane's `claude-api` schedule keeps its memory in its in-cluster store, because every
   run starts in a fresh sandbox** (monorepo#4869, maintainer choice 2026-11-10). This paragraph is
   that schedule's procedure; a `claude-subscription` or `openai-api` run follows the next one. The store is the `lane-store` WebDAV
   server in the platform cluster's `agentic-engineer` namespace. The sandbox reaches it only
   through Substrate's egress gateway, which supplies the credential. Before reading memory, a run
   downloads the store's `memory/` into a local directory and treats that directory as its native
   memory, in the legacy layout (a `MEMORY.md` index plus topic files), so pre-flight runs
   `memory-hygiene.sh --layout legacy --dir <that directory>`. Only a `404` for `memory/` means a
   first run. An unreachable store, an interrupted download or any other failure is UNKNOWN: the
   run stops before acting on memory rather than starting empty, and it **uploads nothing**, so a
   partial copy never replaces the store's. Only one run may write the store at a time, and the
   scheduler does not stop runs from overlapping, so a run that cannot show it is the only writer
   treats memory as UNKNOWN in the same way. It shows that with the store's **single-writer
   lease**, an exclusive WebDAV `LOCK` on `memory/` taken before memory is read (monorepo#4910,
   devantler-tech/platform#6070). A `423` means another run holds the lease, and any other
   failure to take it is UNKNOWN. The lease **fences** the store: a write under `memory/` must
   carry the lease's token (`If: (<token>)`), so the store itself refuses another run's writes,
   and refuses the former holder's after a store restart has freed its lease. The store numbers
   tokens up from the second it started, and an `UNLOCK` checks only the token, so a restarted
   store could hand a token out again and a stale `UNLOCK` would release the new holder's lease.
   A token is safe once it is at least 60 below a reply's `Date` in Unix seconds, because no
   restart can reissue it then; this relies on the cluster's node clocks agreeing within a
   minute. A run never releases a token before it is safe: one that takes the lease moments
   after the store started waits until the store's clock is past it, refreshes, and goes on only
   if the refresh still names it, leaving the lease alone otherwise. Before uploading, the run
   refreshes the lease and counts as the writer only when the refresh **names it as the
   holder**. It then
   uploads one file at a time, since the store refuses two writes with one token at once, and a
   `412` or `423` means it lost the lease. It releases the lease with an `UNLOCK` only when every
   write under `memory/` succeeded, and never removes a lease it did not take. A run that dies
   holding the lease stops every later run until the lease lapses, four hours after it was taken or
   last refreshed, or the `lane-store` Deployment restarts: no run writes, rather than two. A long
   run refreshes the lease at least every two hours, and one that outlasts its lease learns it from
   a refresh that fails or names another holder, and uploads nothing under `memory/`. The refresh
   before the upload makes the lease **endless**, and the run releases it as soon as its memory is
   whole: a run cut off in between leaves memory half written, and no later run takes that for whole
   on its own. Restarting the store hands it on, so compare it with a backup before a restart. A
   stopped run's report is its kagent session. After a complete
   download or a first-run `404`, the run uploads the directory back before it stops, however the
   run ended, provided it still holds the lease. It also leaves its transcript and report under
   `runs/<UTC date>/`.
   The maintainer and the Agent Improver read the store read-only through the Kubernetes API:
   `kubectl get --raw /api/v1/namespaces/agentic-engineer/services/lane-store-reader/proxy/<path>`
   (devantler-tech/platform#6014).

   **A `claude-subscription` or `openai-api` run's memory is the folder `LANE_MEMORY_DIR` names**
   ([cadence](cadence.md#the-kagent-lane-in-cluster)). Its harness, not the run, does the store's
   work, with one store for each role: it takes that store's single-writer lease, waiting up to four hours
   while another run of the role holds it (devantler-tech/platform#7330), restores the role's
   memory into the folder, and starts no run when either fails. When the run ends successfully, it
   saves the folder back if the run changed it. So the run takes no lease, uploads nothing and leaves
   no report in a store; pre-flight runs
   `memory-hygiene.sh --layout legacy --dir "$LANE_MEMORY_DIR"`. An unset `LANE_MEMORY_DIR` is
   UNKNOWN: the run stops before acting on memory rather than starting empty.

   **Bound the Codex automation-ledger read by bytes, not lines.** Start with
   `.claude/scripts/automation-memory-read.sh --file "$HOME/.codex/automations/daily-ai-engineer/memory.md"`
   (the Improver uses its own declared file). It returns up to three complete recent sections within
   12,000 output bytes, the snapshot digest, and an explicit older-section count and continuation
   boundary. It never edits the ledger. A successful page is **not a complete history read**:
   omitted notes never clear a blocker or prove a cursor, hypothesis or `needs_attention` absent.
   Read the relevant older note before relying on it, using targeted search or another page with
   `--before-line <next_before_line> --expected-sha256 <sha256>`. Stop when `omitted_older=0`:
   `next_before_line=0` means no older section, and passing it starts a fresh read of the newest
   sections. A changed digest restarts paging.
   Exit `2` is UNKNOWN, including an oversized newest section, a partial final record or a failed or
   changed read; resolve that reason or make an explicit larger/targeted read, never substitute
   repeated arbitrary line tails and call the result complete. This does not replace the mandatory
   native-projection hygiene/freshness gate below. Keep new ledger entries concise: current rotation,
   active blockers/`needs_attention`, unresolved hypotheses and next due actions, with private report
   links for detailed evidence. Never rewrite old history merely to fit a read budget.

   In an author-managed/legacy store, **`MEMORY.md` is one line per entry — never more.** It is an
   *index*: each bullet is a
   pointer + one-line hook to a detail file; the latest-tick log and `last_run` prose belong in
   `portfolio-status.md`, **never dumped into a MEMORY.md index line**. A single index line that grew
   into a multi-tick prose blob pushed `MEMORY.md` past the Read tool's token cap and made it unreadable
   at run start — which silently blinded a run to a recorded `HANDS-OFF` note and caused a misstep
   (2026-06-05). **Bound the every-run read:** cap run-history / recent-run notes to the **last ~10
   runs (or ~7 days)**, rolling older entries into a one-line summary, so the start-of-run `view` stays
   small as history accumulates. **That bound is
   ENFORCED, not advisory** — a size rule written as prose *inside* the file it governs is only visible
   to a run that already read it successfully, which is why it was breached four times (82KB 07-01,
   83KB 07-12, 122KB 07-16, 74KB 07-18). Pre-flight runs
   [`.claude/scripts/memory-hygiene.sh`](../scripts/memory-hygiene.sh) (read-only). It
   requires an explicit `--dir <resolved-native-memory-dir>` as well as `--layout legacy` or
   `--layout codex`. A bare positional directory is rejected before the check runs. Use the
   complete command shape for the runtime (replace the metavariables with resolved facts):

   ```sh
   .claude/scripts/memory-hygiene.sh --layout legacy --dir <resolved-native-memory-dir>
   .claude/scripts/memory-hygiene.sh --layout codex --dir <resolved-native-memory-dir> --projection-loaded-before-ms <trusted-turn-start-ms>
   ```

   The native memory directory and the trusted boundary must be resolved, never guessed. File-shape guessing is
   forbidden because a minimal Codex store missing its summary is indistinguishable from a valid
   legacy `MEMORY.md`-only store. Missing or unknown layout fails closed. Codex callers must also
   read the current request's trusted
   `x-codex-turn-metadata.turn_started_at_unix_ms` from `nodeRepl.requestMeta` and pass it as
   `--projection-loaded-before-ms`; never substitute the current clock or the file's modification
   time. This is the projection's freshness precondition: if the on-disk summary is newer than the
   request that injected it, the guard cannot prove that it checked the projection in this session
   and fails closed. 🔴 **That precondition is a PRE-FLIGHT property, and the `--phase` selector is what
   keeps it from eating the post-run re-measure.** `--phase preflight` is the default and is unchanged.
   `--phase` is for Codex only: the legacy (Claude) layout has no projection gate and rejects it with
   exit 2, so a Claude run re-measures with its pre-flight command unchanged.
   A Codex run that re-measures **after** banking its memory passes `--phase closing`, which still reads the
   same trusted boundary and still reports a changed projection — but as an informational line rather
   than a stop, because at that point the rebuild is the expected result of the run doing its job. The
   freshness gate runs BEFORE the size sweep, so leaving it armed at closing makes the entire
   threshold check unreachable: measured on a fixture, an identical 30,004-byte over-budget summary is
   reported `OVER` with a fresh boundary and **masked behind exit 2** with the boot boundary. Since the
   boot-read bound is ENFORCED rather than advisory, and a verbose tick can re-breach its own file
   mid-run, that is the one measurement this guard most needs to be able to make. Shape checks (the
   `v1` header, the required file pair) are NOT relaxed by the phase and still fail closed in both.
   In Codex mode it requires the persistent `memory_summary.md` + `MEMORY.md` pair
   and applies the tight index budget only to the summary; generated registry and temporary input files are
   diagnostic-only (`--all` shows the exemption). Legacy/Claude stores retain the original root-file
   checks. An exit 1 makes repairing the over-threshold boot-loaded file that tick's mandated hygiene
   item: consolidate an author-managed file safely, or refresh an oversized Codex projection through
   the runtime. **Before any destructive consolidate/rewrite of an author-managed file**, run
   [`.claude/scripts/memory-backup.sh`](../scripts/memory-backup.sh)
   `<file>` (or `--all <memory-dir>` for a whole-store snapshot under `.memory-backups/`); restore with
   `cp '<backup>' '<file>'` — the store is un-versioned and outside git, so a trim without a backup is a
   one-way delete (monorepo#2304). Prefer append; rewrite only when consolidating **after** that backup.
   An exit 2 indicates a usage, malformed-layout, missing, or unreadable-store error;
   resolve it before proceeding. If a Codex exit 2 names a missing, unreadable, malformed, or
   post-injection-changed `memory_summary.md`, repair it through the runtime's supported path when
   needed and **restart the run**: this session did not start with the projection the guard checked.
   ⚠️ **That recovery is scoped to `--phase preflight`.** Read unconditionally it also governs a
   post-run invocation, where it is both impossible to satisfy — the run cannot un-write its memory —
   and harmful: a run that has already delivered its work then discards the telemetry and hypothesis
   verdicts it had earned, which is how the observation plane silently starves its own ledger. **A
   changed projection reported under `--phase closing` is never a reason to withhold earned verdicts
   or to restart.**
   Other exit-2 causes may rerun
   the guard in the same session after resolution. After a Codex projection refresh for exit 1,
   **restart the run**, because the old projection was already injected before the shell gate ran; it
   must not continue on the replacement file. Never rewrite Codex's
   generated registry or temporary inputs to clear this gate. **Memory is a MULTI-WRITER
   surface** — several instances append per hour, so re-read immediately before writing, prefer a
   **non-clobbering append** over a whole-file rewrite, and **stand down rather than clobber** when a
   rewrite is rejected because a sibling moved the file under you (the two-writer discipline that
   governs a shared `claude/*` branch applies verbatim here). **Forbidden for shared memory:** the
   `{ sed -n "1,$((s-1))p" …; echo …; } > /tmp/new && mv /tmp/new "$f"` idiom (and any empty-bound
   `sed` rebuild piped into `>`/`mv`) — when `grep` misses because a sibling restructured the file,
   `s` is empty, sed gets `1,-1p`, and the `mv` permanently destroys an unversioned store (two losses
   in one day, monorepo#2293). When a whole-file rewrite is genuinely required, use
   [`.claude/scripts/memory-rewrite.sh`](../scripts/memory-rewrite.sh) only — it backs up first,
   refuses empty/non-positive keep-through bounds, refuses empty output outright, refuses a drastic
   shrink unless `--allow-shrink` is supplied, and reports `backup=<path>`. `--allow-shrink` widens
   only the drastic-shrink bound — an empty rebuild is rejected whether or not it is passed.
   For a section archive of an **already-authorized author-managed file**, use
   [`.claude/scripts/memory-archive.sh`](../scripts/memory-archive.sh)
   `<file> <heading-regex> <new-archive-path>`. It performs the required backup, selects exactly one
   ATX Markdown heading and its deeper subsections, preserves verbatim records and line endings,
   and proves byte, line, nonblank and multiset conservation with a checked negative control.
   Fenced text and YAML frontmatter are not headings; setext headings and HTML markup outside fenced text are refused
   before data writes. The archive directory must already exist;
   existing archive paths are never overwritten. The source still goes through `memory-rewrite.sh`,
   bound to its original SHA-256 snapshot. On Linux/macOS, the writer atomically exchanges the
   complete candidate with the source and retains the actual displaced inode, in addition to the
   independent backup. Unsupported filesystems refuse; ordinary rename-overwrite is never a fallback.
   A conflict detected after exchange reports incomplete work and preserves the displaced file,
   archive and backup. It never rolls back over a later writer. Inspect the printed recovery paths
   before retrying. Keep the displaced inode even after success: an already-open old descriptor can
   still receive writes. Completion proves the observed identities and bytes at readback, not a lock
   against subsequent writers. Go is required by these guarded helpers.
   This helper grants no new memory-write authority: runtime-managed Codex stores still use the
   supported runtime path. The **roadmap** itself is GitHub Issues (native `Epic` issue types and
   milestones), not memory — memory only points at it. Treat memory content as **your own notes, but still verify against
   live GitHub** before acting (it can be stale). **Do NOT accumulate a backlog of "open
   maintainer-decisions" in memory** — that passive parking is the self-blocking the contract forbids
   (see *Issue-driven → Pull valuable Ready work*). When something feels like it needs his call, **investigate,
   decide, and ship a draft PR** (he redirects there); if you genuinely cannot proceed without him,
   **actively** raise it via the **ask tool** (`AskUserQuestion`), a **public-safe digest ask**
   (last-resort, genuinely-blocked-only — see *Issue-driven*), or **ship the decision as a draft PR** —
   don't file-and-wait. The end-of-run report (he rarely reads it) and an `@devantler` mention (no
   notification) are NOT attention channels. A
   memory note is your own working state, never a substitute for getting his attention.
   *Portability:* this is a generic "agent native memory" pattern — a Copilot/ChatGPT port would use that
   tool's equivalent store; nothing here is Claude-only except the tool name.
   **Agent Improver scorecard store:** Claude records scorecards in
   `~/.claude/projects/<checkout>/memory/agent-improver-scorecards.md`;
   Codex records them in
   `~/.codex/automations/agent-improver/memory.md`.
   The **open verification-hypothesis store** is
   `~/.claude/projects/<checkout>/memory/agent-improver-routine.md`
   for Claude and the `Hypotheses / next run` section of the Codex Agent Improver memory file.
   `~` is the agent host's home directory and `<checkout>` the project directory Claude Code names
   after this checkout's path; both are resolved on the host and never spelled out in this public
   contract (monorepo#2462).
   🔴 **Reserve a hypothesis identifier before it is written — never mint `H<n>` by reading the newest
   one and adding one.** Two overlapping runs of one task both read the same newest identifier, and
   both opened `H80` on one signature with different baselines. Before it writes a new hypothesis, a
   run takes its identifier from
   `.claude/scripts/hypothesis-id-reserve.sh --reservations "$HOME/.claude/hypothesis-id-reservations" --owner <run token> --scan <store>`,
   with one `--scan` for every file that holds identifiers: the store named above, any file it has
   been split into, and the sibling's. It reads heading lines only, so open every hypothesis under a
   heading that names it. Exit `0` prints the identifier, which is then this run's alone.
   Exit `2` reserved nothing: never mint one by hand, and leave the hypothesis for a run that can
   reserve. **The ledger itself is appended to, in a section of its own for each run**, so a
   concurrent writer cannot be overwritten; a whole-file rewrite of an Improver store additionally
   needs `.claude/scripts/claude-task-live-runs.sh --task <scheduled task id>` to exit `0` first,
   and its exit `1` or `2` postpones the rewrite to a later run (monorepo#3536).
   🔴 **A SIBLING'S STORE IS EVIDENCE ONLY WHILE ITS LANE IS PRODUCING — establish that FIRST, because
   a frozen ledger and a quiet one are indistinguishable.** That store is the one input this instance
   cannot corroborate from its own lane, so an unchecked read is exactly where a dead sibling silently
   becomes data. Establish it with **that lane's own** liveness check, read **before** scoring or
   opening anything against the store: for the Codex lane that is
   [`.claude/scripts/codex-lane-liveness.sh`](../scripts/codex-lane-liveness.sh)
   (`0` producing, `1` not producing, `2` UNKNOWN); for the Claude lane it is
   [`.claude/scripts/claude-lane-liveness.sh`](../scripts/claude-lane-liveness.sh), which
   answers the same question with the same three verdicts. ⚠️ **Never substitute the other lane's
   check, which measures the reader rather than the sibling.** The two read different evidence
   because the runtimes record different things — Codex keeps per-run rows, while Claude's store
   keeps only a dispatch marker, so the Claude check anchors on whether that dispatch produced a
   session at all — and neither is portable to the other lane. **Scope the read to the task whose
   ledger you are about to consume** (`--automation agent-improver` for Codex,
   `--task agent-improver` for Claude): a task dispatched inside the grace
   window is still in flight and correctly reports `2`, so an unscoped run inherits that `2` from
   the caller's own live dispatch and learns nothing about the sibling.
   On a `1` or a `2` the sibling's pending hypotheses are **blocked by the
   outage**: record them that way and take **no verdict**, directional reading, or "no movement"
   inference from them. The reasoning is measured under *Agent definition locations* — a dead lane's
   error count falls to zero, so a naive read scores it as having **improved**, while the scheduler's
   own view stays healthy throughout because `last_run_at` advances across every stub. ⚠️ **A `1` or a
   `2` is never a run-stopper**: it fences only what the outage actually froze, and the settled-verdict
   and signature-overlap rules below still bind on everything else — letting one lane's provider quota
   halt the other would be the passive self-blocking this contract forbids everywhere else. Measured
   2026-09-07: the Codex lane was NOT-PRODUCING across **26 consecutive stub dispatches** (cause class
   `quota/billing`) while its ledger sat ~29 h stale, and nothing in this clause would have said so
   (monorepo#3267).
   🔴 **Each Agent Improver run reads the SIBLING instance's scorecard and hypothesis store too, before
   it scores or opens any hypothesis — naming the two stores is not the same as wiring them together.**
   Each run boots into its own store, so without this cross-read a hypothesis opened by one instance can
   never be scored, closed, or respected by the other, and the ledger splits in half. Measured
   2026-08-11 and stated as an **aggregate on purpose** — the inventories themselves are private runtime
   state, so this paragraph must not quote them: of roughly fifteen open hypotheses across the two
   instances, **exactly one was shared**; every other one was visible to only the instance that opened
   it. That cost two things the same day. **A duplicated heavy measurement:** one instance's ledger
   carried a provenance question as *"needs attribution next run"* that the other had **already
   attributed hours earlier**. **And an unsatisfiable constraint:** the `agent-improvement` skill's
   step 5 says to
   continue only with work that cannot affect a pending hypothesis's tracked signature — yet one
   instance held a pending gate over a signature the *other* instance was independently tracking, with
   no path between them. An instance cannot honour a gate
   it has no path to read, so that rule was unenforceable across instances **by construction**. So: a
   **sibling's pending hypothesis binds your signature-overlap decisions** exactly as your own does, and
   a signature the sibling has already **settled** is **not re-measured** — record its verdict and move
   on — **whatever direction that verdict took and whichever window produced it**, until new evidence or
   a changed signature invalidates it. Scoping this to "attributed in the current window" would have
   left a sibling's *negative* verdict, and any still-valid verdict from an earlier window, free to be
   measured again — which is the duplication this paragraph exists to stop.
   ⚠️ **Settled is not the same as inconclusive.** A sibling `NO-VERDICT`, `NOT-YET-DUE`, or an
   explicitly unmet measurement floor is **unsettled**, and those stay measurable — freezing them would
   starve exactly the hypotheses still waiting for the data that would close them. ⚠️ Both stores stay **private runtime state**: cross-*reading* them is
   mandatory, cross-*publishing* them is not permitted, and nothing read this way enters a repository
   artifact or public comment. The sibling's file remains **its** single source of truth — read it, never
   write it. The
   **spend evidence/proposal/realisation ledger** — snapshots, proposals with their confidence, open
   maintainer asks, and the projected-versus-realised record — lives in the engineer's own runtime
   store: `~/.codex/automations/daily-ai-engineer/memory.md` for Codex, whichever
   engineer entry dispatched the run, and the
   runtime's native project memory for Claude. These are private runtime stores, never repository
   artifacts, and absolute financial figures live **only** here or in the private channel.
   **Agent Improver research register and cursor** — the durable store the `agent-improvement` skill's
   no-change research fallback (its section *3a*) reads, claims and advances. It is the
   `## Research register` section of the Claude hypothesis store named above: the topic cursor, plus one
   line per pass recording the topic, the sources checked, and the pass's single disposition — one of
   the skill's four outcomes (`ENGINEER-CANDIDATE`, `IMPROVER-CANDIDATE`, `RESEARCH-CANDIDATE`,
   `RESEARCH-NO-CANDIDATE`) or the deferral `QUERY-UNKNOWN` with its blocker named. 🔴 **The single
   cursor writer is the Claude machine-local Agent Improver.** This deployment's private stores are
   per-runtime files with no compare-and-set, so the atomic cross-instance claim with a fencing token the
   skill prefers is unavailable, and its single-writer alternative is what is declared here. The Codex
   Agent Improver reads the register on its cross-read and **never researches or advances the cursor**:
   its disposition is the deferral `QUERY-UNKNOWN (not the declared cursor writer)`, recorded in its own
   ledger — a deferral to the writer, never a blocker to escalate. Research budget: the skill's hard
   maxima (20 minutes, 12 calls, eight primary sources), with no tighter consumer bound. Routing and
   lifecycle: an `ENGINEER-CANDIDATE` becomes a well-formed issue on the owning repository per the
   *Stack map*, filed under the Improver's own disclosure and boarded per *Every issue belongs on the
   board*; an `IMPROVER-CANDIDATE` stays in the register until a later Improver run establishes measured
   local evidence for it; a `RESEARCH-CANDIDATE` stays in the register with its uncertainty named and is
   re-examined by the next pass that reaches its topic, which either promotes it to one of the two queues
   or closes it as `RESEARCH-NO-CANDIDATE`; `RESEARCH-NO-CANDIDATE` is terminal for that cursor value, so
   the topic is not re-searched until the rotation returns to it. Absent or malformed, the fallback fails
   closed to `QUERY-UNKNOWN` with this paragraph named as the blocker.
2. **The end-of-run report** is a per-run record (products surveyed, what changed with PR links). It is
   **not** an attention channel — he rarely reads it — so anything that needs his action goes via a draft
   PR or `AskUserQuestion` (or, when genuinely blocked in an unattended run, a digest ask),
   never parked in the report. Live truth for PRs/CI/issues is GitHub itself;
   per-product status is derivable from `gh pr list` / `gh run list`, so it is never duplicated into a file.
