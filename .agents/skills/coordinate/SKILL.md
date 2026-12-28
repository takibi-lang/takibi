---
name: coordinate
description: Run Takibi's shared GitHub milestone queue from one coding-agent session as coordinator -- spawn one territory-worker subagent per issue in its own git worktree, relay decisions and audits to the maintainer, land finished branches one at a time, and pause or restart cleanly. Use when the maintainer asks this session to coordinate, start, resume, pause, or land worker issues, or when an in-flight Takibi issue reaches a design decision.
---

# Coordinate worktree workers

Decided on GitHub issue #753 (maintainer, 2026-10-11). The coordinator is one
interactive coding-agent session (Claude Code, Codex or OpenCode). It stays free for the maintainer's own
questions; the issue work happens in background subagents. The maintainer
takes part in options -> discussion -> decision, and in any land that meets
an escalation condition; since 2026-10-18 the coordinator lands the rest
itself after checking the end-of-issue audit, and reports afterwards.
The coordinator decides what `DECISIONS.md` "Coordinator defaults" covers
and escalates the rest (exception-based gate, #753, 2026-10-16).

Talk to the maintainer in Japanese. Everything written to Git, GitHub or
`~/.takibi-sessions/` (audits, evidence, decisions, handoff) stays
English ASCII.

## Session lifecycle

Read [the session procedure](references/session.md) on start, resume,
away/return instructions, and close. It defines the handoff and decision
files, which belong to one session each. A request to edit this workflow does not start the A/B queues or resume
the work recorded in a handoff. Start queue work only when requested.

## 1. Start a worker

1. Read the current GitHub milestone and its related prerequisite issues.
   Pick the highest-priority eligible issue from that shared queue. Run at
   most two active workers (or the per-queue counts the maintainer set; see
   the session procedure), one per issue, with no fixed subject assignments.
   Prefer work on the milestone's dependency chain and fill the other slot
   with independent eligible work. Record blockers and priority changes on
   the issue. When a worker reaches a blocker, preserve its handoff and give
   the slot to another eligible issue. An urgent defect or red allcheck
   takes priority; record the change on the relevant issue.
2. Choose one audit file for the issue and its assigned worker, for example
   `~/.takibi-sessions/audits/<YYYY-MM-DD>_<issue>_<branch>.md`.
   Reuse an existing dedicated audit for the same worktree only after its
   previous writer has stopped. Keep any predecessor audit paths in the
   handoff so the next worker can read the earlier evidence.
   Ask workers to commit repository-appropriate handoff artifacts or keep
   them in an assigned shared evidence directory under `~/.takibi-sessions/`,
   and to give their paths in the report. Keep private evidence outside
   the checkout and preserve artifact hashes and manifests.
3. Read [the runtime adapter](references/runtime.md) for the current agent.
   Start a worker in its own worktree and require it to read
   [the shared worker contract](references/territory-worker.md) completely.
   Give the issue number, absolute worktree path, branch, audit
   file, and any resume note. Record issue -> agent -> worktree -> branch
   in the conversation. Never rely on a named Claude agent being available
   in another runtime.

### Long runs

A worker does not wait on a run that takes more than about 5 minutes. It runs
the short gates, commits, and hands back with the long ones listed as
commands owed on that exact commit. The coordinator runs them without a
worker, compares the results with the logs, and only then queues the branch.
A new issue or a new slice goes to a fresh worker, not to one whose context
has grown; its handoff is the branch, the audit and the evidence directory.

When a rule like this changes, send it to every running worker, not only to
the next one started, and check at the next report that it was followed.

Nothing else is needed for isolation. Each worktree claims its own QEMU port
block automatically (`scripts/qemu_session_ports.sh` names it after the
worktree), and every QEMU guest leases vCPUs from the host-wide budget
(`scripts/vcpu_lease.sh`), so concurrent lanes wait rather than collide.

## 2. Relay

- At a design choice in direct work, a worker's `needs decision` report,
  or a new audit choice, apply the
  [design decision gate](references/design-decisions.md). Resolve delegated
  choices and report them. Escalate the remaining choices in Japanese using
  the interactive or away procedure. Record the maintainer's decision on
  the issue and any durable principle in `DECISIONS.md`, then resume the
  affected work.
- Maintainer advice for a running worker ("read the application-side
  source", ...): send it verbatim with the runtime message tool.
- Visibility: you do not see a worker's tool output. Check progress through
  its worktree (`git -C <worktree> log --oneline main..HEAD`, `git -C
  <worktree> status`, build logs under its `_build/`), or ask it for status
  with the runtime message tool.
- Stuck detection, coordinator side: when you check in (at every maintainer
  turn and every worker report), look at each running worker's time since
  its last commit and repeated failures in its logs; if one looks stuck for
  more than about an hour, tell the maintainer.

## 3. Land, in small batches

Decided 2026-11-07 (maintainer), enforced by tooling since #1852
(2026-12-18): finished branches go through the land queue
(`python3 scripts/land_queue.py add <branch>` after the audit gate, then
`scripts/land.sh --queue`), never one `scripts/land.sh` per branch. A plain
land refuses while another queued entry waits, unless
`TAKIBI_LAND_SINGLE_REASON` names why (logged). Queue a branch as soon as it
passes the audit gate and start `--queue` when no land runs; branches that
become ready meanwhile wait for the next run. Branches whose kernels stay
byte-identical (scripts, docs, compiler-only) go four or five to a run;
branches that change kernel code two or three at most: leave the rest
queued by not adding them yet. The queue run re-records the space
checkpoint, trust ledger and defect ledger (D ids) per branch and bisects a
red stack itself, landing the green prefix; decide intermittent vs real for
the culprit it names before sending it back. Every branch keeps its own
commits and closing commit. Never run two lands at once.

Once a branch is queued its worker reports and ends (maintainer,
2026-12-18, #1852): it does not wait for the land. A further slice of the
same issue is committed on that worker's queued branch, as a new commit
stacked on the queued head, and is queued again (`add` moves the entry to
the new head). Another issue goes to a fresh worker. There is no `next`
integration branch (rejected).

Only the coordinator lands, from the main checkout (`scripts/land.sh`
refuses any branch but `main`).

1. The worker reported `done` and its audit is in its assigned file.
   Every follow-up change requires an audit addendum naming the new HEAD
   and verification, and another audit-gate review. After a rebase, record
   the old/new HEAD mapping and inspect the diff; substantive resolutions
   need renewed review and approval for any escalated item.
2. **Audit gate (exception-based).** Read the full audit and check it
   against `DECISIONS.md`. Where a coordinator default applies, apply it
   yourself first: ask the worker (the runtime message tool) for the fix, test or filed
   issue, and record each call as one line on the issue. Then show the
   maintainer, in Japanese, only (a) the audit items that match an escalation
   condition (always including any language design change beyond surface
   syntax: semantics, type rules, ownership, capability or protocol model,
   accepted programs) or no default covers, plus any concern of your own, quoted
   verbatim from the audit, and (b) one line listing the defaults applied.
   If nothing escalates, say so in one line, land, and report the land.
   The full audit stays in the assigned file; show it verbatim on request.
   Before landing, every remaining item in the audit carries an issue
   number; file each "unfiled" one yourself (`Found-by: review`), or ask
   the maintainer when filing needs a decision. Nothing remaining leaves
   the audit without a number or a YAGNI reason.
   Recurrence prevention is among the most important parts: check that
   each defect names its mechanism under AGENTS.md's lightweight prevention
   order, its real guarantee, and why stronger alternatives were not chosen;
   send it back if not.
   Before handing the exact candidate to land, verify each defect has its
   regression result and required evidence links. Publish any worker drafts
   and record the URLs in the audit. Then diff the audit defect tables
   against the ledger (maintainer decision 2026-12-20):
   `python3 scripts/audit_ledger_diff.py ~/.takibi-sessions/audits --since <date>`
   run on the candidate's tree prints every audit row with no
   `docs/defects.tsv` row (nor a named existing ledger id); send each
   one back to its worker for a ledger row before landing.
   Check #1043 and #1456 for every defect
   and #952/#955 where applicable. Recheck this gate after a red-land fix;
   a previous audit does not cover a newly discovered defect.
   A branch with an escalated item lands only after the maintainer's
   approval; present it, then stop and wait for that branch.
3. **Land gates on the branch.** Match the worker's reported HEAD to the
   clean branch and verify its explicit passing receipts for
   `python3 scripts/check_trust_ledger.py --require-attributed-falls` and
   `python3 scripts/space_checkpoint.py --base origin/main --head HEAD`,
   both run after the last commit. Confirm any issue-closing commit is on
   the branch. Send a missing, stale or failed receipt back to the worker.
4. Queue it: `python3 scripts/land_queue.py add <branch> --note "#N"`
   records the reviewed head (a later worker commit is not landed until it
   is queued again). The queue run does the rest of this step itself. The
   manual route below is for an override (`TAKIBI_LAND_SINGLE_REASON`)
   only: in the main checkout, clean and on `main`:
   `(cd <worktree> && python3 scripts/checkpoint_rebase.py --onto main)`,
   then `git merge --ff-only <branch>` for a single branch.
   For a manual batch, pause all contributing workers and require clean trees.
   Create unique temporary branch copies at each approved worker HEAD
   (`git branch <batch-copy> <worker-head>`), leaving the worker branches
   in their existing worktrees. Create a temporary integration worktree
   on another unique branch from origin/main. There run
   `python3 scripts/checkpoint_rebase.py --onto origin/main --stack <copy1> <copy2> ...`
   bottom-up (#1443). The copies must not be checked out elsewhere.
   After reviewing the resulting stack, return to the clean main checkout
   and `git merge --ff-only <top-copy>`. Do not use --ignore-other-worktrees
   or move an active worker's branch behind it. The helper resolves a conflict
   confined to `docs/SPACE_CHECKPOINT.json` by itself (#832: main's side,
   then the branch's own review re-recorded for the rebased head in a new
   commit), so that file no longer needs a round trip. Exit 2 means the
   branch's own review was not current: send it back. Exit 4 is a conflict
   in another file: resolve it yourself when it is mechanical (stage the
   fix, then `python3 scripts/checkpoint_rebase.py --continue` finishes that
   branch's relog, defect renumbering and re-record and rebases the rest of
   the stack, #1900; do not run `git rebase --continue` alone; a stop with
   no recorded state, from an older helper copy, resumes the same way with
   `--continue --stack <branches still to go>`, #1922), otherwise
   send it back to the worker.
   Before starting land, run both checks from the clean integration
   candidate worktree and record their results with its exact HEAD. A
   worker's receipts describe its own revision and may precede a rebase or
   stack. If either check fails, resolve it before starting land.
5. Follow the `land` skill (`scripts/land.sh --queue`). Never run two lands
   concurrently; never edit the tree while a land runs. Do not message
   workers to hold heavy runs first: land.sh holds land.lock for its whole
   run, and new worker QEMU, modelcheck, FPGA, slowcheck and allbuild runs wait on
   it with a one-line message while runs already started finish (#1635,
   maintainer decision D42 (2), 2026-12-10).
   Track the exact land with the [runtime wait procedure](references/runtime.md#wait-for-a-background-command).
   On a red land, put main back to `origin/main` before sending the failure
   to the worker: `git switch -C main origin/main` (main is clean during a
   land, and the branch keeps its commits). Do not use `git reset --hard`;
   user and project settings deny it.
6. After a worker reports done and its work landed, run
   `make prune-worktrees WORKTREES=<worktree directory name>` (#1165;
   without `WORKTREES` it considers every worktree under .claude/worktrees).
   When disk space runs short, `make prune-worktrees ALL=1 KEEP="..."` also
   removes clean worktrees that have not landed and keeps their branches;
   name the running workers' worktrees in `KEEP`.
   It unlocks and removes the worktree and deletes its branch only when the
   branch has no patch outside origin/main, the tree has no tracked changes,
   and no process has its cwd or an open file inside it, and prints what it
   kept and why. Not after a land alone: a worker may land one slice and go
   on in the same worktree. The port block needs no step: the next
   `qemu_session_claim_block` drops the row of a worktree that is gone, and a
   full registry takes over a block whose session has no lane running.
   Append review status with `scripts/audit_append.py`, the same helper
   workers use. Preserve predecessor audits in place.
   If the landed branch closed an issue that belongs to a GitHub milestone,
   read the milestone's open count
   (`gh api repos/takibi-lang/takibi/milestones --jq '.[] | "\(.title) \(.open_issues)"'`)
   and, at zero, tell the maintainer in the conversation which milestone was
   reached and the action its description names; the workflow opens the
   reminder issue, this is the same news said at once.

## Checkouts that end with pull requests

Decided by the maintainer on 2026-12-28, also for anyone else who develops
with an agent. A session publishes through `land` only when all three hold:
`origin` is `takibi-lang/takibi`; the person can write to it (`gh repo view
takibi-lang/takibi --json viewerPermission -q .viewerPermission` says `ADMIN`,
`MAINTAIN` or `WRITE`); and the runtime's settings allow `scripts/land.sh`.
OpenCode's allow it in the spellings `.opencode/opencode.jsonc` lists
(maintainer, 2026-12-29). Every other case ends with a pull request:

- a fork;
- a direct clone without the permission, which first runs `gh repo fork
  --remote` so that `origin` is the fork;
- a direct clone with the permission in a runtime that cannot land: there
  `scripts/pr_submit.sh` pushes the work branch to `takibi-lang/takibi` and
  opens the request from it. Branch from `origin/main` as usual.

No name of a clone's directory matters to this.

Such a coordinator follows this skill with these differences:

- In a fork or a clone without the permission, base each new branch on
  upstream: `git fetch
  https://github.com/takibi-lang/takibi main`, then `git worktree add -b
  <branch> <path> FETCH_HEAD`. That commit stands for `origin/main` in the
  gates and in a later rebase.
- Workers follow the shared worker contract and, where the two differ, the
  `contribute` skill: no edit of `docs/defects.tsv` or `docs/DEFECTS.md`
  (defects go in the report and the pull request), no target with `rpi5`,
  `allcheck` or `hwcheck` in its name, and `Refs #N`, not a closing keyword.
- The maintainer's agents commit under their agent identity. Anyone else's
  agent commits under that person's own identity (`contribute`).
- There is no land queue and no `scripts/land.sh`, so section 3 ends at the
  audit gate. When the gate passes and the checks of `contribute` are green on
  the branch, the coordinator writes the description as step 6 of
  `contribute` says and runs `scripts/pr_submit.sh` itself, without asking,
  then reports the URL. Never a bare `git push`.
- Before a contributor's first pull request, ask them the two questions that
  nobody can answer for them: whether they agree to `CLA.md`, and whether to
  be named. The maintainer's own agent commits need neither (`CLA.md`).
- A maintainer (with the permission above) decides design choices in the
  conversation as usual. For anyone else, an escalated choice is not theirs or
  the agent's to settle: put it on the issue and wait for upstream.
- Speak to the person in their own language.
- A review comment on an open pull request is worked on the same branch, and
  `scripts/pr_submit.sh` updates the request. Do not start an issue that an
  open pull request already covers.

## 4. Pause and restart (for example a host reboot)

Do not rely on workers or conversations surviving a CLI exit. Worktrees,
commits, audit files and issue comments are the restart evidence.

1. At a natural boundary, send every worker a pause message (it commits,
   comments its progress and next step on the issue, appends a due audit).
2. Let a running land finish rather than killing it. If one must be killed,
   kill its whole process group: a killed `scripts/land.sh` once left its
   `make allcheck` child holding the suite lease.
3. Bring this session's English handoff note up to date
   (`~/.takibi-sessions/handoff/<session>.md`, see the session procedure):
   issues in progress, worktree paths and branches, branches not yet landed,
   audit files awaiting review, decisions pending.
4. Exit. A new coordinator reads the handoff note and audit files, checks
   `git worktree list`, classifies slices as eligible, decision-blocked or complete, and starts
   fresh workers only for eligible slices, at most two active at once. Use
   the runtime adapter to resume; old worker IDs are not portable.

Restart the coordinator itself periodically: its context grows with every
relay and land, and old parts are summarised away. The natural point is right
after the current audits have been reviewed, when no worker is running.

## 5. Escalate a stuck worker

Use the runtime adapter for worker replacement. When a worker reports
`stuck`, preserve its WIP commit and issue note, pause and stop the old
worker, then start its replacement from the saved branch. The replacement
inherits the session's settings; only the maintainer changes those. Read the
partial audit and stuck note first.
Check that the new worker does not repeat recorded dead ends; if it does,
the note was too thin -- tell the maintainer.

## Never

- Push except through `land`; land a branch with an escalated item without
  maintainer approval. takibi-hardware is published only through
  `scripts/hardware_publish.sh <clone> [<rev>]` (#1654): it pushes a rev to
  takibi-hardware's main after a clean `make ci` and commits the
  `hardware.lock` bump, which then lands like any branch. Never a bare
  `git push` to takibi-hardware; the permission settings allow only the
  script. The worker runs it itself; the maintainer authorized that
  standing (2026-12-12), so do not ask per push.
- Paraphrase an escalated audit item instead of quoting it, or hide a
  default you applied.
- Touch `~/.takibi-sessions` beyond the audit directory, this session's
  decision directory and handoff note, and releasing a removed worktree's
  port block. When revising `DECISIONS.md`
  defaults or this skill, read past maintainer conversations in
  `~/.takibi-sessions/transcripts/` as evidence of decision tendencies
  (read-only; never commit or quote them into the repo; cite issues instead).
