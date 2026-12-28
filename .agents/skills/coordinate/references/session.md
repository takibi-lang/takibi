# Shared session procedure

This is the same workflow for Claude Code, Codex and OpenCode. Natural-language requests
express the work; a client command such as `/goal` is only a runtime wrapper.
Use it only when available and explicitly requested. Never create a persistent
goal merely because the maintainer asked to resume a session.

## One handoff and one decision record per session

Decided by the maintainer on 2026-12-28. Several containers share
`~/.takibi-sessions/`, each working other milestones. Get the session name by
running this, never by guessing or by looking at which files exist:

```
echo "${TAKIBI_SESSION:-$(basename "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")")}"
```

The devcontainer sets `TAKIBI_SESSION` to the workspace folder name; without
it, the answer is the folder name of the main checkout, also from a worktree.
Write only the files of that name, and create them when they are missing.
Another session's handoff and decision record may be read for what it learned,
but its open tasks, questions and approvals are not yours: do not take one over
unless the maintainer asks, and an approval recorded there approves nothing
here.

- Handoff: `~/.takibi-sessions/handoff/<session>.md`.
- Decisions: `~/.takibi-sessions/decisions/<session>/`.
- Audits, evidence, caches and leases stay shared.

Another session's handoff and decision files are read-only background for
what it learned. Never resume its worker, branch or issue, never answer or
close its pending decision, and do not take an issue from a milestone that
its handoff lists. The old `handoff.md` and the files directly in
`decisions/` are history.

Keep the handoff current: rewrite it when a worker starts or ends, a branch
is queued or published, or a decision is asked or answered. A session can
end without warning, for example when its tokens run out, and the handoff is
then all that the next one has. It names the milestones this session works.

## Usual session flow

Decided by the maintainer on 2026-12-09. A session normally runs:

1. "resume" (`/coordinate` plus a resume request): run Start and resume below.
2. A request to continue the milestone queue in away mode, optionally with a
   worker count ("away mode, continue the M1 queue with 2 workers"). Use
   that count instead of the default two. Away mode then stays on for the
   rest of the session; a status question does not end it.
   The request may name several milestone queues, each with its own count
   ("M1 queue with 2 workers, M4 queue with 1 worker"; M<n> is GitHub
   milestone number n). Each queue keeps its own slots: a queue whose work
   is decision-blocked or exhausted leaves its slots idle and does not lend
   them to another queue unless the maintainer says so. All queues share
   one away decision file, one land queue (never two lands at once; batch
   across queues only when the branches are independent) and the vCPU and
   RPi5 leases.
3. Status check during away mode: list unresolved decisions with their
   options, costs and recommendation from the away decision file, and say
   whether the maintainer must power-cycle the RPi5 (or do any other manual
   hardware step). Keep away mode and the running workers going.
4. Close request: file every remaining audit item without an issue number
   (`Found-by: review`), pause workers, and write the handoff as in Close
   and handoff below.
5. After the handoff, run `make prune-worktrees` and end the session.

## Start and resume

Before scheduling work, read `~/.takibi-sessions/handoff/<session>.md`, the current GitHub milestone and its prerequisite issues,
`DECISIONS.md`, and the audit and decision files named by the handoff. If no
handoff exists, say so and reconstruct from Git and issue comments. Verify
`git status`, `git log`, `git worktree list --porcelain`, and the relevant
issues: the handoff is a snapshot, not proof that its commits are landed or
its workers still live. Preserve dirty trees and unlanded branches.

Restore the issue/worker/worktree/branch table, outstanding verification,
audits and pending decisions. Resume with fresh workers using the runtime
adapter. Do not start a duplicate worker for work another live session owns.
Pending decisions remain pending across runtime changes. A legacy handoff
may name a shared audit for several issues. Keep that path as read-only
predecessor evidence and assign a dedicated file to each resumed worker.
Preserve the old paths in later handoffs until their evidence is resolved.

When asked to keep taking work, continue eligible milestone issues and
prerequisites with at most two active workers, one per issue. An issue blocked on a decision does
not block unrelated eligible issues. Respect dependencies and existing scope
and land gates. When no eligible work remains, report the blockers and wait;
do not invent work or repeatedly poll without a purpose.

## Maintainer away

Enter away mode only on an explicit request. Pause the affected issue when a
maintainer decision is needed, preserving its branch, progress, next step
and partial audit. Continue other eligible issues, including another issue
in the slot freed by the paused worker. Never infer approval
from absence or elapsed time, and do not land an escalated branch.

Ask at once only a decision that blocks a land or a queue. Hold the rest
in the decision file and present them together at the next status check
(decided 2026-12-10, #753).

Consolidate newly needed decisions into one English Markdown file for the
away period, `~/.takibi-sessions/decisions/<session>/<YYYY-MM-DD>.md`. Reuse that file
for the period; if the date's existing file belongs to another period or
session, choose a unique suffix. Preserve prior contents. Record for each:

- Issue, worker, branch, worktree and relevant audit.
- The exact question, evidence, options with costs, and recommendation.
- What is blocked, what can proceed independently, and decision status.

The coordinator writes decisions; workers report them to the coordinator.
Do not write into a repository-local `.takibi-sessions/` by accident. The
canonical session directory is `~/.takibi-sessions/`; resolve shorthand in
conversation to that directory unless the maintainer explicitly chooses a
different location. Do not copy private session notes into tracked files.

## Maintainer returns

In the usual flow the maintainer answers decisions while away mode stays
on: record each answer and resume only the work it authorizes. Leave away
mode only on an explicit request.
Switch back to interactive decision handling immediately when requested.
List the actual filenames containing unresolved decisions, with a brief
issue summary. Do not mark those decisions resolved merely because the
maintainer returned. Present new decisions in the prompt and wait for an
answer for the affected work. Record answers in the decision note and on the
relevant issue, and record durable principles in `DECISIONS.md` as required
by the coordinate procedure. Resume only the work those answers authorize.

## Close and handoff

Pause workers cooperatively. At each worker sub-session boundary require the
shared contract's audit and recurrence-prevention review, even for a partial
slice. Let any land finish; do not write tracked files during it.

On an explicit close/handoff request, reconcile the actual Git state and
bring the English `~/.takibi-sessions/handoff/<session>.md` up to date.
Include:

- Timestamp, checkout, agent runtime, main and origin/main hashes.
- Worker, issue, absolute worktree, branch and HEAD for every active or
  paused slice, plus whether any worker or command is still running.
- Active land handle, or its PID, boot and start identity, and absolute console log path.
  Preserve a known terminal exit receipt with its candidate.
- Uncommitted changes, unlanded commits, last verified HEAD, checks and
  failures, and exact next steps and already-tried dead ends.
- Audit filenames and review status; pending decision filenames and blockers.
- Away/interactive mode, the standing queue request and its worker count,
  and publication status.
- Whether a manual RPi5 power cycle or other hardware step is pending.

Preserve unresolved older entries while updating the snapshot; never erase
another live coordinator's handoff. The next session must verify the snapshot
again and must not rely on old worker IDs. Keep session notes outside Git;
tracked guidance and GitHub text remain English ASCII. No additional
end-of-session skill is needed.
