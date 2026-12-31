---
name: land
description: Integrate and publish finished work -- rebase onto origin/main, run a clean `make allcheck` on the rebased HEAD, and push exactly that HEAD when it is green. Use at a natural boundary (an issue finished, a milestone, a fix whose recurrence prevention is done), not after every commit. Do not use to test work in progress.
---

# Land finished work

The rule this procedure exists for: **the commit that is pushed is the commit
that `make allcheck` passed.** Rebasing after the check would publish a
combination nobody tested.

## Before starting

- Every change is committed and the working tree is clean. If it is not,
  stop and say so. Never stash or auto-stash: the uncommitted change may be
  the maintainer's.
- Space review is current under [the milestone policy](../../../docs/SPACE_REVIEW.md).
  The source-bound checkpoint is required for production changes; a feature
  or stage milestone measures, while an unchanged small correction may reuse
  evidence with a reason. `land.sh` checks it after rebasing and before allcheck.
- The unit is finished. For every defect fixed in it, the `defect-followup`
  skill has been completed.

For each fixed defect, verify the recurrence-prevention receipt from
`defect-followup` before starting the gate: regression result, owning issue,
required GitHub comment links, and disposition of remaining prevention.
Repeat the receipt check for any defect fixed during a land retry.

## Procedure: the land queue is the path (#1852)

Ready branches are queued and landed together, so one clean allcheck covers
several branches instead of one each:

    python3 scripts/land_queue.py add <branch> [--note "#N slice"]   # per ready branch
    python3 scripts/land_queue.py list
    scripts/land.sh --queue

`--queue` rebases the queued heads, in queue order, into one stack on
`origin/main` (`checkpoint_rebase.py --chain`, with every re-record below
per branch), then runs the plain procedure below on the stack's top. Green:
the whole stack is pushed and the queue empties. Red (exit 1): it bisects
over the stack's prefixes, each probe a full plain land of that prefix's
top that pushes when green, so the green prefix lands; it prints `CULPRIT
<branch>` for the first red prefix and drops it from the queue, and the
branches after it stay queued, untested. A branch whose rebase onto the
stack stops is printed as `BLOCKED` and dropped, and the rest go on.
A pull request branch (`land-pr-N`, made by `scripts/pull_merge.py`) is not
rebased: its merge is made again on the new base and only the commits after
it are rebased, so the author's hashes stay and GitHub shows it as merged.
`land.sh` refuses, before allcheck, a commit whose pull request merge lost its
approved head (#2449).
Every probe is a complete land, so every pushed commit passed a clean
allcheck on exactly that commit. An intermittent red can blame the wrong
branch: read the failing lane against `docs/KNOWN_INTERMITTENTS.md` before
sending a culprit back. A red whose every failed lane was still queued for
vCPUs (its lease wait never granted, or killed in the queue) is not a
branch's fault: land.sh exits 5 (`ABORTED-infra`), and the queue bisects
nothing, drops nothing and keeps the unlanded branches queued (#1907).

A plain `scripts/land.sh` (one branch fast-forwarded into `main`) refuses
with exit 2 while another queued entry is not in HEAD, so nothing queued is
forgotten. `TAKIBI_LAND_SINGLE_REASON="<why it cannot wait>"` overrides;
the reason is appended to `.git/takibi-land/queue-overrides.log` and the
land log. Queue state and its log (`queue.tsv`, `queue.log`) are under
`.git/takibi-land/`.

Once a branch is queued its worker reports and ends (maintainer,
2026-12-18, #1852): it does not wait for the land. A further slice of the
same issue is committed on that worker's queued branch, as a new commit
stacked on the queued head, and is queued again (`add` moves the entry to
the new head). Another issue goes to a fresh worker. There is no `next`
integration branch (rejected).

Worker load during a land (#1852): land.lock stops new worker QEMU guests
and heavy runs, except while a hardware.lock land runs `hardware-linux-sim`,
whose verdict no host clock changes (`land_route_lane_needs_quiet` in
`scripts/land_route.sh`, #2006: load-only waiters start, a second land does
not); outside a land, worker guests together hold at most
`TAKIBI_QEMU_WORKER_VCPU_CAP` vCPUs (default half the budget) and a land's
lease requests go first; worker makes are never reniced or ioniced for a land, since that made
wall-clock-bounded gates (langcheck's 10 s member bound, compiler-fuzz)
fail during lands (#1852 measured 4-14 spurious member failures); and a
worker process
never holds the suite lease during a land: it waits for a running land,
and a holder is ended with a `yielded the suite lease` line once a land
starts (rerun it after the land).

## The plain land

`scripts/land.sh` is the only way an agent pushes: a direct `git push`
stays denied in the permission settings, and the script enforces the rule
above in code. It:

1. refuses a dirty tree (uncommitted tracked changes, or an untracked file
   that is not ignored, #1771), a detached HEAD, or a branch other than `main`;
2. fetches and rebases onto `origin/main` through
   `scripts/checkpoint_rebase.py` (#832): a stop whose only conflict is
   `docs/SPACE_CHECKPOINT.json` takes origin/main's side, and the branch's
   own review (which had to be current for the branch before the rebase) is
   re-recorded for the rebased head in one new commit, which the gates below
   test; a `docs/TRUST_LEDGER.json` conflict also takes origin/main's
   side, and the branch's ledger entries are re-appended on the rebased
   tree when they are missing or no longer check (#1438); the defect
   ledger is rebuilt on the rebased tree (`scripts/defect_rebase.py`,
   #1852): a D id at or below origin/main's highest is renumbered after it,
   with the branch's own added lines that name it, cited commits follow the
   rebase, and `docs/DEFECTS.md` is regenerated, in one commit; any other
   conflict stops with exit 4 as before;
3. records `HEAD` as the tested commit; on the full route it first prints
   `scripts/lane_delta.py`'s estimate of the branch's allcheck lane CPU
   delta and the projected total against `scripts/check_lane_budget.py`'s
   limit, a WARNING that never stops the land (#1569, maintainer decision
   D17 (A)). Only the coordinator's land changes that budget (D21): a
   warning is taken to the maintainer, not answered by raising the limit
   on a branch. It then runs `make langcheck` as a quick gate (test and
   linuxcheck run once, inside allcheck: #1852 measured them costing 6-8
   min a land as prechecks with no precheck red in 22 lands);
   after it passes, runs `make clean && make allcheck`, logging to
   `.git/takibi-land/allcheck-<commit>-<n>.log`, one per attempt so a re-land
   of the same commit keeps the earlier log, with `land: phase <name> at
   <UTC> (+<s>s)` lines that time each phase (#1857);
   before that clean it moves every failing lane's archived capture
   (`_build/*-failures`) to `.git/takibi-land/failures/`, and keeps only the
   newest five of those and thirty allcheck logs, so evidence survives the next
   run and the directory cannot grow without bound; a red allcheck copies
   every `_build/kernel-*` capture (images left out) to
   `.git/takibi-land/<commit>-<n>/`, newest five kept, and names that
   directory and each runner failure archive's reason in the allcheck log
   itself, beside the `_build` path the runner printed (`land: kept ...`,
   `land: failure archive ... (was ...)`, #875, #1956, #1997);
   inside that allcheck, `riscvcheck` (D54, #1668) runs `riscv32-bare-qemu`
   when `scripts/riscv_tier.py` classifies the rebased `origin/main...HEAD`
   as software or full, and otherwise prints `SKIP riscvcheck` and writes a
   0 CPU-s skip receipt; the full tier and the FPGA lanes are never run by
   land (`docs/RISCV_TIERS.md`);
   inside that allcheck, an allowlisted QEMU lane whose declared inputs are
   unchanged reuses its last green verdict, and the log lists every reused
   lane (#1555, `docs/LANE_INVENTORY.md`). Board lanes always run, except
   the two GEM TX lanes: `gemtxcheck` runs them when the pushed range
   changes what they exercise (#2938, `scripts/gem_tx_lanes.py`), which
   lengthens that land.
   `TAKIBI_LAND_FULL=1 scripts/land.sh` runs every lane; run it when land.sh
   announces that a full land is due (none in 7 days);
   except on the light route: when every path the push changes is listed in
   `scripts/land_light_paths` (README, HISTORY, AGENTS, CLAUDE, DECISIONS,
   `.github/`, `.agents/` and `.claude/`), it runs `make langcheck` alone instead. The list names what
   may skip, so anything unlisted -- all of `docs/`, contract documents such
   as `EFFECTS.md` -- takes the full route. Land such edits in their own push
   to use it; mixing them with source sends everything through allcheck;
   and except on the lock route (#1687): when the push changes
   `hardware.lock` and every other path is in `scripts/land_light_paths` or
   `scripts/land_lock_paths` (the defect ledger and the RISC-V/FPGA notes,
   each justified there), it runs `make langcheck` and then every lane that
   reads `hardware.lock` -- `fb-contract-check` and the full RISC-V tier's
   lanes except the FPGA ones (`scripts/land_route.sh --lanes`) -- with no
   clean and no kernel QEMU or board lanes. A kernel or script file beside
   the lock sends the push through the full route. The route is the log's
   first line and a row of `.git/takibi-land/routes.tsv`; the weekly full
   land and the next full land cover what a light or lock land skipped.
   `scripts/land_route.sh [BASE [HEAD]]` prints the route without landing;
4. pushes exactly the tested commit as a fast-forward of `main`, and only
   if `HEAD` did not move and `origin/main` is still its ancestor.

Act on its exit status:

| Status | Meaning | What to do |
| --- | --- | --- |
| 0 | pushed, or nothing to push | report; relay a `perf measurement due` line (#1158): `make perf-weekly` and the weekly `make riscv-tier RISCV_TIER=full` (#1556) run as separate jobs when no land is queued, never inside land |
| 1 | a quick gate, clean or allcheck red; with `--queue`, also a culprit or blocked branch after the green prefix landed | fix the named quick lane/clean failure, or see below for allcheck; send a culprit or blocked branch back to its worker, then queue it again |
| 2 | precondition failed (including a single-branch land refused while others are queued), or a tracked file changed while allcheck ran | fix the tree/branch or current space checkpoint, then rerun; never edit the tree during a land |
| 3 | `origin/main` moved | rerun; the whole allcheck runs again. After two such rounds, stop and report |
| 4 | rebase stopped | usually a conflict: resolve it if you understand it, otherwise stop and ask; then rerun. The script supplies a committer identity for the rebase itself, so a missing git identity is not a cause |
| 5 | `ABORTED-infra`: allcheck red, and every failed lane was still queued for vCPUs (#1907); nothing pushed, no branch blamed | find what held the vCPUs (a lane's outer timeout around its lease, #1899, or another session's guests), then rerun the queue |

## When allcheck is red

Follow AGENTS.md: a red allcheck comes before any other work.

- **Known intermittent.** If the failing log contains a Symptom string
  from `docs/KNOWN_INTERMITTENTS.md`, you may rerun allcheck **once**.
  Before rerunning, comment on that row's issue with the date, the lane, the
  commit, and the run's lane timing artifact path, and update the row's
  "Last seen" date, then run `scripts/land.sh` again. A second red run is a
  real failure, whatever it matches.
- **Real failure.** Diagnose it (use `debug-kernel` for kernel failures), fix
  it in a new commit, run `defect-followup` for it, and start again from
  step 1.
- **Hardware absent.** A runner that finds no board refuses with a message
  naming the device, for example `no Raspberry Pi Debug Probe ttyACM device
  found`. A lease can also report consecutive reset or load failures that
  need a power cycle. In either case, **stop and wait for the maintainer**.
  Do not push on `make cicheck` alone and do not retry. The board may be
  unplugged on purpose, for example while another session runs a
  multi-hour soak. Waiting for a lease another session holds is normal and
  needs no action.

## Report

Tell the maintainer, in the language of the conversation, in about three
lines: pushed commit and what it contains; or red, with the lane, the cause,
and what happens next; or stopped, with what the maintainer needs to do.
