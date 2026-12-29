# Runtime adapters

The shared coordinate procedure and worker contract define behavior. Runtime
names below only adapt spawning, messaging, waiting and stopping. Inspect the
available tool schemas before calling them; do not invent unavailable fields
or treat instructions as a substitute for tool permissions.

## Claude Code

Use Agent with `subagent_type: "territory-worker"` and
`isolation: "worktree"`. The definition in
`.claude/agents/territory-worker.md` loads the shared worker contract.
For resume, inspect the preserved worktree first. Start a fresh worker
without automatic worktree creation, requiring it to change to that absolute
worktree before any command; confirm cwd and branch. If the runtime cannot
launch there, use a newly isolated worktree and a unique branch based on the
saved HEAD (`git switch -c <unique-branch> <saved-head>`), preserving the old
worktree and recording the replacement in the handoff. Never try to check
out the old branch in two worktrees.
Use SendMessage for follow-up instructions and TaskStop when available to
stop a worker. Record the worktree actually returned by the tool.

Models (maintainer, 2026-12-28): no file in this repository names a model or
an effort level. Every subagent inherits both from the coordinator session,
so pass neither when starting one, here and in the other runtimes.
`scripts/check_agent_model_names.py` refuses a setting in an agent file.

A gate runner (`subagent_type: "gate-runner"`, defined in
`.claude/agents/gate-runner.md`) runs a given list of gates on a fixed commit
and edits nothing. Prefer a background Bash task of the coordinator when exit
statuses are enough; it uses no tokens while it runs.

A worker's prompt cache lasts 5 minutes. A worker that waits longer has its
whole context written again, which was about 70 percent of all worker cache
writes in the day measured on 2026-12-23. This is why workers do not wait on
long runs (see "Long runs" in the shared procedure).

## Codex

Use the available subagent tools (for example spawn_agent, send_input,
wait_agent and close_agent). A named Claude agent definition and Claude's
`isolation` argument are not portable inputs. In the spawn prompt, require
the shared worker contract and an explicit absolute working directory.

Before spawning, create a separate branch and Git worktree:

```
git worktree add -b <unique-branch> <main-checkout>/.claude/worktrees/<unique-name> origin/main
```

For a resume, inspect `git worktree list --porcelain`, branch and status first.
Reuse the existing worktree if no worker owns it. Never create a second worker
in that tree or check out an already-owned branch elsewhere. Ask the worker
to confirm its cwd and branch before editing. Tool-level agent separation
alone is not Git worktree isolation.

The `.claude/worktrees/` directory is retained as the existing runner and
`make prune-worktrees` compatibility location for both agents. Its name does
not assign ownership to Claude. Do not move existing worktrees for a runtime
change. Workers use the commit identity of the agent actually running them.

## OpenCode

Written from the OpenCode v2 documentation on 2026-12-28; no session has run
it yet. Check the live tool schema and report what differs.

The skills under `.agents/skills/` are read as they are, and
`.opencode/commands/coordinate.md` gives `/coordinate`. Start a worker with
the `subagent` tool and the agent `territory-worker`
(`.opencode/agents/`). There is no worktree isolation: create the branch and
worktree as in the Codex section and require the worker to confirm its cwd
and branch before editing.

A subagent runs in the background; the call returns a session id, and a
message arrives when the child goes idle. Pass the same id to send a
follow-up. No tool stops a child: send a cooperative pause, and ask the
maintainer to interrupt it if it does not answer. The worker agents name no
model, so each inherits the model of the coordinator session.

The `shell` tool stops a foreground command after two minutes unless
`timeout` says otherwise; `background: true` returns at once and notifies.

`.opencode/opencode.jsonc` denies a bare push, hardware publishing and
destructive commands. It allows a land only in the spellings it lists, such as
`scripts/land.sh --queue`, never `scripts/land_queue.py land`; run it with
`background: true`. The worker agents deny the land, and a pull request goes
through `scripts/pr_submit.sh`. `.opencode/plugins/` runs the two policies of
`scripts/hooks/` before a shell command. The deny rules match command text only, and OpenCode
has no classifier that judges what a command does. So before a branch is
offered, read its diff of `scripts/`, the `Makefile` and the registries for a
check that was weakened or exempted, or a budget that was raised.

## Wait for a background command

Prefer the runtime's background completion notification or its exact
execution handle. In Claude Code, use the background Bash task and its
completion notification. In OpenCode, use a background `shell` command and
its notification. In Codex, poll the exact execution session if the
runtime returns one. Apply the same rule to worker checks. A timeout on an
observation leaves the recorded job in flight until its status is known.

If the handle cannot survive the handoff, record the launched process PID,
its boot and start identity from `bash scripts/wait_land.sh --identity <pid>`,
and the absolute path of the captured console log. From the same Linux PID
namespace, observe it with `bash scripts/wait_land.sh <pid> <identity> <log>`. The helper stops when
that identity exits and shows the console tail. Get the exit status from
the original runtime/parent or a saved exit receipt. Otherwise report it
as unknown and reconcile the candidate's log and remote HEAD before
deciding whether publishing succeeded or another land is needed.

Use the actual job identity instead of searching for command lines by
name. The aggregate lease is held for only part of a full land and is
absent on a light land, so it cannot attest to completion.

## Common limits

If subagent tools are unavailable, report that the two-worker workflow cannot
run in this runtime; preserve the handoff and do not simulate parallel workers
in the coordinator's checkout.

Send a cooperative pause before closing a worker. A returned tool status is
not evidence that a child build or land process has stopped: inspect any
recorded process and lease before restarting work. Do not stop another
session's processes. Restarted sessions use files, branches and issue comments
as evidence; old conversation IDs are only diagnostic context.
