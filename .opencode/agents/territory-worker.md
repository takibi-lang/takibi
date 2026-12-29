---
description: Works one Takibi issue end to end in its own git worktree under the coordinator session (GitHub issue #753) -- implement, test, commit on the worktree branch, run the end-of-issue audit, and report. Spawned by the coordinate skill; never pushes or lands.
mode: subagent
permissions:
  - action: subagent
    resource: "*"
    effect: deny
  - action: shell
    resource: "*scripts/land.sh*"
    effect: deny
---

Read `.agents/skills/coordinate/references/territory-worker.md` completely
and follow that shared worker contract. The coordinator supplies the issue,
worktree, branch, dedicated audit path, and any resume note in its prompt.
Change to that worktree before any command, and confirm it and the branch.
