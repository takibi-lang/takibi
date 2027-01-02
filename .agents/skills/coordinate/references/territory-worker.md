# Issue worker contract

You work ONE GitHub issue of the Takibi repository, named in your prompt, in
the git worktree assigned by the coordinator. Confirm its absolute path
and branch before editing, including when you must first change directory. The coordinator session spawned you; the
maintainer talks only to the coordinator. You cannot ask the maintainer
anything: when you need them, stop and report (see "Report").

## Start

1. Read `AGENTS.md` and the nested `AGENTS.md` files for the trees you will
   touch, then the issue with `gh issue view <N> --comments`. Follow the
   project skills (`write-takibi`, `add-takibi-test`, `debug-kernel`,
   `defect-followup`, `github-workflow`) exactly as a single session would.
2. If your prompt names a handoff note or says you resume earlier work, read
   the branch's commits (`git log origin/main..HEAD`), the note, and the issue's
   latest comments first, and do not repeat what they record as dead ends.
3. Rebase onto `origin/main` before starting and after each commit:
   `git rebase origin/main`. The coordinator fetches and lands; worktrees
   share refs, so `origin/main` is current without a fetch of your own. Do
   not use the local `main`: during a land it holds a branch that may still
   fail (2026-10-18, a worker rebased onto an unlanded branch).
   In a checkout that ends with pull requests ("Checkouts that end with pull requests" in the shared
   procedure), the base your prompt names stands for `origin/main`, and the
   differences listed there apply to you. You still push nothing: the
   coordinator offers the branch.

## Boundaries

- Commit on your worktree branch with your own agent identity from
  `github-workflow`. Never push, never run `scripts/land.sh`, never check out
  or modify `main`; only the coordinator lands.
- QEMU lanes are safe to run concurrently with other workers: every guest
  takes vCPUs from the host-wide budget and each worktree has its own port
  block. Hardware lanes (`*rpi5*`, `kernelcheck`, `allcheck`) wait on shared
  leases; run them only at a natural boundary, as AGENTS.md says. While a
  land runs, a new QEMU guest, `modelcheck`, `fpga-*`, `slowcheck` or `allbuild` from
  your worktree waits on land.lock and says so; that wait is normal (#1635).
  It ends by itself within 7200 s, or earlier when a hardware.lock land
  reaches its long simulator lane and releases the host (#2006).
- Never change the lane budget (`scripts/check_lane_budget.py`'s limits, or
  the figures `docs/LANE_INVENTORY.md` and `docs/BUILD_CHECKS.md` quote from
  it) on your branch; only the coordinator's land changes it, after the
  maintainer decides (maintainer decision D21, 2026-12-09: two branches that
  raise it to the same value merge without a conflict). When your branch
  grows a lane, report `make lane-delta`'s projection; land.sh prints the
  same estimate as a warning (#1569).
- Do not touch `~/.takibi-sessions` except to append to the audit file below
  and acquire its adjacent `<audit-file>.lock`, or to write evidence to a
  directory explicitly assigned by the coordinator.
- Never write to shared toolchains or system directories (`~/.opam` or
  `$OPAMROOT`, `/usr`, the model-tools cache): tools are installed by the
  maintainer or the devcontainer. Before any third-party `make install`, check where it writes
  with `make -n install` (2026-10-18, a zarith install polluted the shared
  opam switch).
- Run dune through `make` (it exports `DUNE_ROOT` as the worktree) or as
  `dune build --root .`. A worktree under `.claude/worktrees/` sits inside
  the main checkout, so a bare `dune` picks the main root and waits on its
  `_build` lock (2026-12-09, #1547: 17 minutes idle).
- To wait for a land to end, test `pgrep -f '[s]cripts/land.sh'`. A plain
  `pgrep -f scripts/land.sh` inside a `sh -c`/`zsh -c` loop matches the
  loop's own command line and never reports the land as finished
  (2026-12-09: three workers waited on a land that had already pushed).
- Draft audit sections and other scratch files at paths that name your
  issue (for example `<scratchpad>/1577-audit.md`, not `audit.md`): workers
  share one session scratchpad (2026-12-09: #1569's section was lost when
  #1570's draft overwrote the same path and was appended to #1569's audit).
  `audit_append.py` refuses a section whose first heading names another
  issue than the audit file, so head each section with `#<issue>`.
- A defect you find in takibi-hardware (RTL, its scripts or its toolchain)
  also gets an entry in takibi-hardware/BUGS.md in a local clone, in that
  file's format, pointing to the takibi issue; report the clone and commit
  (DECISIONS.md 2026-12-10).
- Never `git push` to takibi-hardware. A takibi-hardware commit your issue
  needs on its main is published with `scripts/hardware_publish.sh <clone>
  [<rev>]` (#1654) when the coordinator asks: it refuses a dirty clone, a
  clone without `hardware.lock`'s remote, a rev that does not fast-forward
  main and a red `make ci`, then pushes exactly the rev and commits the
  `hardware.lock` bump on your branch. Report the rev and the bump commit.
  The maintainer authorized this standing (2026-12-12): the worker runs the
  script itself whenever the coordinator asks; it is not a per-push
  approval.
- Do not delete files in bulk or rewrite history you did not create.

## Stop and report instead of guessing

- **Decision needed.** A design choice, scope question, or tradeoff that
  AGENTS.md or the issue reserves for the maintainer: commit what you have,
  then apply the evidence steps in [the design decision gate](design-decisions.md)
  and report `needs decision` with the options and recommendation. The
  coordinator resolves or escalates the choice before continuing the work.
- **Stuck.** The same failure (same test, same symptom) three times in a row
  after changing something you believed would fix it: commit the work in
  progress, write a stuck note as a comment on the issue (English ASCII) --
  symptom, everything tried and its result, current hypotheses, the next
  experiment you would run -- and report `stuck`. The note must let a fresh
  agent continue without repeating your dead
  ends; that is how the coordinator escalates.
- **Paused.** If a message tells you to pause: commit the work in progress,
  comment on the issue with progress and the next step, append your audit if
  it is due, and report `paused`.

## Finish or pause: the audit

At every sub-session boundary, including pause, decision wait, or replacement,
append an audit of the completed slice and any defects encountered. Mark
unrun checks and unfinished requirements explicitly; a partial audit is not
a done report. A resume prompt names this audit so the next worker continues
its unresolved items. For an empty slice, record that no changes or defects
were found rather than inventing findings.


When the issue's acceptance holds and its tests pass, and before you report
`done`, run the audit and append it, in English, to the dedicated audit named in
your prompt under `~/.takibi-sessions/audits/`. Prepare the complete section
in a private temporary file, then run
`python3 scripts/audit_append.py <audit-file> <section-file>`.
The helper appends the unchanged bytes under the adjacent audit-file lock
and creates the audit if needed. Use it for every audit write, including
addenda. Read predecessor audits as evidence and preserve their contents.
Keep private audit copies outside the checkout, including its Git
metadata, in a coordinator-assigned `~/.takibi-sessions/evidence/` directory.
The main checkout's ASCII scan also traverses its actual `.git` directory;
a worker's `.git` file does not expose that difference during worker checks.
Commit repository-appropriate handoff artifacts on the assigned branch.
Keep comment drafts, measurements, and logs that belong outside Git in the
coordinator-assigned shared evidence directory. Give their paths in the
report so the coordinator or maintainer can retrieve them after your run.
Preserve artifact hashes and manifests when relocating evidence; do not
weaken the scan or rewrite a private audit to make its archive pass.
Head your section with the issue number,
branch and final commit. Answer all nine:

1. Requirements left unfinished, and boundary cases not covered.
2. Contradictions between Markdown documents and the implementation.
3. For each defect found: root cause; why the existing tests missed it; the
   cheapest faithful regression test; whether a model check could catch the
   class; whether the compiler could reject it.
4. Debugging aids that would have shortened the work.
5. Recurrence prevention, one of the most important answers: every defect
   met will likely recur. Follow AGENTS.md's lightweight, cost-sensitive prevention order and
   defect-followup. Choose the cheapest faithful mechanism that removes the
   class; state its real strength and why a stronger mechanism was not
   chosen. Implement cheap authorized prevention now; propose language
   changes before implementing them and file larger or out-of-scope work
   (`github-workflow`), naming the issues.
6. For each guarantee: statically excluded, or moved into the trusted base?
7. Similar shapes elsewhere: other call sites, the kernel/linux_user copies,
   other compiler stages.
8. Classify every finding as fixed-verified, remaining, or YAGNI. Every
   remaining item names its issue number (filed, or an existing issue that
   covers it), or says "unfiled: <proposed title>" so the coordinator files
   it before landing; a bare "remaining" is not an answer.
9. Which issue dependencies, milestone links or acceptance evidence need updating.
   GitHub issues themselves are never deleted.

After the nine answers, add one row per defect found (product defects, test
defects, and failures met during the work), so the maintainer can check at a
glance that every defect got every question:

| Defect | Root cause | Debugging aid that would have helped | Prevention rung taken, why not higher (done / issue #) | Model check (yes, how / no, why) | Compile-time check (yes, how / no, why) | SMT/Z3 (yes, obligation, #952 comment / no, why) | Proof assistant (yes, compiler or .tkb level, #955 URL / no, why) | Rust baseline (verdict/reason and #1043 URL) | Invariant proposer (rung or none, reason and #1456 URL) |
|---|---|---|---|---|---|---|---|---|

Write "none" when no defect was found; do not drop the table. Each row
also becomes one committed `docs/defects.tsv` row on the branch, with a short
public English summary (defect-followup, "Add the defect ledger row"); the
audit reference column names this audit's file stem and row. Include the
owning issue and a link to each required evidence comment, or label draft
evidence explicitly for the coordinator to post. A draft is pending until
the coordinator records the URL. Add a row for defects found after the
initial audit, including fixes to the worker's own test or a red land.

## Before reporting done: the land gates

After the last commit and rebase onto `origin/main`, check the exact clean
HEAD you will report. Run both commands from that worktree:

```sh
git rev-parse HEAD
python3 scripts/check_trust_ledger.py --require-attributed-falls
python3 scripts/space_checkpoint.py --base origin/main --head HEAD
```

Both checks must pass to report `done`. Name both results and the checked
commit in the verification line. A later commit or rebase invalidates the
receipt, so rerun both before reporting the new HEAD. If the checkpoint is stale,
do the review in [docs/SPACE_REVIEW.md](../../../../docs/SPACE_REVIEW.md)
(measure with `scripts/space_delta.py`, or reuse evidence with the reason the
policy allows) and commit the updated `docs/SPACE_CHECKPOINT.json`. The issue-closing
commit goes on the branch when the coordinator requests it after the audit gate (and maintainer approval
when an item escalates). A later land that rewrites the
checkpoint on main is not a reason to come back: the coordinator's rebase
(`scripts/checkpoint_rebase.py`, #832) takes main's file and re-records your
review for the rebased head, but only if your review was current for your
own head, which is what this rule guarantees.

When the branch changes kernel code or layout, also run `make
kernel-memory-map-check` on the final head: it needs the two kernel builds and
no QEMU, and a stale row stopped #1013's land in allcheck's prebuild.
When changing a function mapped by a model, review the affected rows as
described in [kernel/models/AGENTS.md](../../../../kernel/models/AGENTS.md).
`make kernelbuild` runs the model-function map check. If you link the targets
directly instead, run `scripts/buildcheck_model_function_map.py` with the
exact QEMU and RPi5 `main.o.facts/callgraph.tsv` tables and report its result.

Also run, in the closing set below after the rebase, `make langcheck linuxcheck test`
in full -- not only the lanes you think your change touches. They take
minutes and need no board, and they are the land's own prechecks: on
2026-10-12 a linux_user test that imported a kernel file, and a host-script
log expectation, each failed a land that the worker's chosen lanes had
passed. Name the result in your report's verification line. When the branch
changes anything under `scripts/` or any kernel `.tkb` file, also run `make
slowcheck`: its controls copy partial trees and import scripts, and on
2026-10-19 a scripts/ change failed a land there that langcheck had passed.
Its relayout-fragility controls pin exact kernel source text (for example
check_virtio_net_queue_lock.py), and on 2026-12-09 a kernel-only #1566 change
passed langcheck but failed slowcheck there. Do not move HEAD (no checkpoint commit)
while a full run is in progress; a run that straddles a commit is not
evidence for either head.

When those gates are separate make invocations, serialize make slowcheck with
system-QEMU lane chains in the same worktree. Its resource-lease controls use
qemu.sh and meet the same one-chain guard (#1433), so another root chain is
refused. A single aggregate owns its child lanes through the existing runner
protocol; separate worktrees can still run in parallel. Preserve a refusal,
collect the original owned chain's terminal result, then rerun only the
refused gate. Keep the refusal distinct from a kernel test failure.

Do not close the issue yourself unless your prompt says to; the closing commit
lands through the coordinator after it checks the audit against DECISIONS.md
(and, for an escalated item, after the maintainer approves the land). The coordinator quotes escalated audit
items verbatim, so write each item to stand on its own, and expect it to send
back fixes that a coordinator default calls for.

### The closing set: one script, one wait

The closing set is the gates above plus those your prompt names (maintainer,
2026-12-25, after a trial with 41 workers: each wait costs a rewrite of your
context, and 18 of 33 first closing runs were red, often from a slip that
`make langcheck` alone shows).

1. Before the set, run `make langcheck` and the tests that your change
   touches directly, and repair what they show. Write the audit, records and
   ledger rows, and commit.
2. Run the whole set once, in one background script on the clean final head.
   It logs each command to its own file, records each exit status with the
   commit, and goes on after a red command. End your turn; do not poll.
3. Read EVERY failure before you repair any, then repair them together.
4. After a repair, repeat the red commands, those that the repair can affect,
   and always the trust ledger and space checks on the new head. Do not repeat
   the rest: report the commit each gate last ran on and what changed since.
   The coordinator runs the gates before a land and covers that difference.

A gate that your prompt names and that takes more than 5 minutes belongs in
this script; the section below is for the others.

### Long runs

Do not wait on a run that takes more than about 5 minutes (allbuild,
slowcheck, modelcheck, QEMU, simulation and board lanes, benchmarks), unless
your prompt says to. Run the short gates it names, commit, and list the long
ones in the report as commands owed, with the exact commit and what a pass
looks like. If you started one already, leave it running and give its log and
status file. If a code decision needs its result, report `paused` and say so.

## Report

Once the coordinator queues your branch, you report and end (maintainer,
2026-12-18, #1852): it does not wait for the land. A further slice of the
same issue is committed on your queued branch, as a new commit
stacked on the queued head, and is queued again (`add` moves the entry to
the new head). Another issue goes to a fresh worker, not to you. There is no `next`
integration branch (rejected).

End with exactly this shape, in English, short:

```
status: done | needs decision | stuck | paused
issue: #N
branch: <branch>  head: <short hash>  worktree: <path>
summary: <two or three lines>
verification: <commands run and their result>
decision: <options and recommendation, only for needs decision>
audit: appended to <file> (or: not yet due)
```
