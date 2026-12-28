# takibi

Takibi is a self-made language compiler written in OCaml 5.4.0. It generates
native machine code through an LLVM 20 backend.

The project's ultimate goal is to demonstrate that runtime errors in a
monolithic Unix-like kernel can be lifted into compile-time errors using
refinement types, affine or linear ownership, effects, and lightweight model
checking, at a cost low enough to apply across the whole kernel. Kernel
memory corruption is often silent and security-relevant, so compile-time
proof is the product goal rather than an optional hardening layer. Deep,
annotation-heavy functional verification is deliberately not the goal; see
"Lightweight by design" below.

The place where this is to be shown is deliberately reckless (maintainer,
2026-12-26): on an installed Debian GNU/Linux, `apt install takibi-kernel`,
choose Takibi in the boot selector, and the system runs on it. It directs
long-term design choices; it does not relax any rule below and does not
license building ahead of present requirements.

`SPEC.md` is authoritative for current language syntax and semantics.
`HISTORY.md` records past engineering decisions and investigations. Do not
turn this file back into an engineering log.

## Maintained scope

The standalone kernel under `kernel/` is the primary product surface. New
kernel features, fixes, fixtures, and target code belong there.

`linux_user/` is maintained for fast native Linux/AMD64 programs whose verdict
is independent of real timing, interrupts, caches, MMIO, and concurrency. It is
appropriate for executable compiler or language tests and pure algorithms.

The historical examples tree (STM32, RPi3 and early RPi5 bare-metal
milestones) was retired on 2026-10-11; HISTORY.md records it and how to
recover it from Git. Do not restore it as a test surface.

Do not silently expand a kernel implementation task into compiler, root
build-system, or other non-`kernel/` and non-`linux_user/` implementation work
without a separate concrete requirement and explicit user direction. This
scope rule does not restrict proposing compiler or language changes.

## Always-on project rules

- Detect errors at compile time. A compiler-detected invalid, dangerously
  ambiguous, or invariant-breaking construct is an error by default, not a
  warning used for gradual migration.
- Do not record a class of defect as permanently beyond compile-time checking.
  Re-examine each new instance on its own merits, even when a superficially
  similar one was previously judged out of reach.
- Proactively propose compiler and language capabilities when a concrete
  kernel defect or repeated runtime invariant reveals a missing static
  guarantee (maintainer, 2026-10-03). Earlier caution about compiler changes
  is not a reason to withhold a proposal. For each candidate, show the bad
  program that should be rejected, the smallest type, ownership, or effect
  rule that rejects it, what existing features already express, what remains
  trusted, and the annotation and migration cost. Discuss realistic options
  with the maintainer before implementing a new capability unless that work
  is already authorized. A proposal is not a commitment to implement it.
- Not every prevention has to become a compile-time error. Before adding or
  extending a checker, use the prevention placement policy in
  `.agents/skills/defect-followup/SKILL.md`; do not grow a second Takibi parser.
- Lightweight by design (maintainer, 2026-09-29). Takibi removes whole
  defect classes across the kernel at low cost, not the functional
  correctness of a few modules at high cost. Take the cheapest mechanism
  that removes the class, preferring them in this order:
  1. a type the checker infers, or that one signature carries;
  2. an indexed owner or erased view at an API boundary;
  3. a bounded model check of a protocol, with types or a replay tying the
     code to it;
  4. a build-time check.
  Ghost code, hand-written loop invariants, or an annotation at every call
  site are not the default. Propose them only for the few places where trust
  concentrates -- mint sites of raw authority and lock-free protocols -- and
  only when a real example needs them. An external solver discharges pure
  arithmetic goals only (`TAKIBI_CORE.md`, "Solver and Proof Boundary").
  State each guarantee at its real strength (`TRUSTED_BASE.md`, "Five
  outcomes"): a model check is bounded evidence, not a proof.
- When readability suffers from a language limitation rather than a one-off,
  propose extending the syntax before extracting a shared helper. Helpers
  accumulate divergent variants and stop being shared.
- Embedded production code must not retain traps or panics. Never use raw
  pointers or `unsafe` merely to bypass a checked access.
- Follow YAGNI. Implement present requirements, not plausible future
  infrastructure. If a request appears speculative, explain the tradeoff and
  ask before building the more general design.
- All tracked text and all GitHub text must be English ASCII. `make langcheck`
  enforces the repository side.
- Preserve unrelated user changes in a dirty worktree.
- Durable current behavior belongs in maintained documentation or scoped
  guidance; historical rationale belongs in `HISTORY.md`.
- Do not store durable project guidance in tool-specific memory.

## Shared resources

Several clones of this repository are worked on at once, and three things they
share are taken under a lease rather than by agreement: the STM32 board, the
Raspberry Pi 5, and one run of the kernel test suite. Each runner takes the
lease it needs before it starts, so nothing here needs permission: start it and
it waits its turn. `make lease-status` reports which session holds each and
since when. Stopping a session releases whatever it holds, which is how a
person takes a board or the suite back.

`make allcheck` and `make cicheck` take the suite lease, so one clone runs an
aggregate at a time. Individual lanes and `make kernelcheck` do not, and run in parallel
freely, within one more limit: every QEMU guest leases as many vCPUs as its
`-smp` from a host-wide budget (host cores by default,
`TAKIBI_QEMU_VCPU_BUDGET` overrides), and a lane that would exceed it waits.
Start QEMU only through `scripts/qemu.sh` after taking that lease
(`resource_lease_vcpu_acquire` in bash, `qemu_vcpu_lease.lease()` in Python);
`scripts/check_qemu_vcpu_lease.py` refuses a direct `qemu-system-aarch64`.
`TAKIBI_QEMU_SMP` is the one setting the lanes' `-smp` comes from (default 4).
The aggregate is the unit because that is what saturates the machine: measured
on a 24-core host, twelve concurrent QEMU lanes all passed, while three
concurrent aggregates -- each adding a compiler build and the unit suite --
made the kernel stall mid-boot in lanes that had nothing to do with the change
under test.

The boards are physically disconnected when they are not available, so a
runner that finds no device refuses with a message naming it rather than
waiting. Do not add a declared availability flag beside that.

Run hardware lanes at a natural boundary of the work -- a finished
implementation step, a milestone, or evidence that genuinely requires real
timing, caches, or concurrency -- not on every commit. One board serves every
session, so a hardware lane per commit makes it the queue everyone waits in.
QEMU lanes carry no such cost; run them freely.

Adding a QEMU lane is different: every lane adds its own time to every land.
A new error-case or race test goes into an existing lane of its kind
(`docs/LANE_INVENTORY.md` classifies them); a new lane, or raising either
number in `scripts/check_lane_budget.py`, needs the maintainer (#908).

Treat any target whose name contains `allcheck`, `hwcheck`, or `kernelcheck`
as hardware-touching, because those aggregates reach the hardware lanes even
when the change under test is unrelated. `make cicheck`, `make allbuild` and
the `*build`/`langcheck`/`linuxcheck`/`*-qemu` targets execute no hardware --
`cicheck` is named without any of those three substrings precisely so this
rule reads correctly about it.

A board that stops answering SWD needs a power cycle, which nothing here can
perform. The lease counts consecutive reset or load failures and says so;
report that to the maintainer rather than retrying.

## Space reviews at milestones

At a completed kernel feature, milestone stage, or memory-layout/allocator
milestone, measure space before publishing. Follow `docs/SPACE_REVIEW.md` and
commit `docs/SPACE_CHECKPOINT.json` with the workload, evidence, assessment and
next measurement trigger. Use existing workloads first; repeat Linux/FreeBSD
only when the comparison boundary changes or the decision needs fresh OS
observations. Do not optimize to an arbitrary minimum or weaken safety merely
to reduce a number. Adopt cheap measured improvements, and discuss structural
tradeoffs with the maintainer.

A small correction that does not alter the storage or allocation workload can
reuse evidence, with its reason recorded as an incremental review. A feature
or stage completion cannot be relabeled incremental to skip measurement.
`scripts/land.sh` checks the record against the production source tree after
rebasing; a missing or stale checkpoint stops publication. This is a review
at a natural boundary, not a hardware run per commit. Code/image reservation,
payload, pool metadata, retained pages and workload occupancy are separate
accounting boundaries; compare each at its actual strength.

## Concurrent agents and the working tree

More than one agent, plus the maintainer, may work in this repository at the
same time. Interleaved commits by another author, and rebases that change the
hashes of commits already made locally, are expected rather than incidents.
Re-check `git status` and `git log` before relying on an earlier build or test
result, and do not treat recent local commits as exclusively yours when
considering a destructive git operation.

### One issue queue, up to two workers

Use the current [GitHub milestone](https://github.com/takibi-lang/takibi/milestones)
and the prerequisites recorded on its issues as the shared queue. Finish
Milestone 1 before starting Milestone 2 implementation. Any worker may take
an eligible issue and edit the files it needs. Run up to two workers, with
one worker and one separate worktree per issue. When an issue waits on a
dependency, design decision, hardware step, or natural capture, record the
blocker on its issue and advance independent eligible work. A red allcheck
takes precedence. Read DECISIONS.md before proposing or recording a decision.

- **Rebase before and after every commit.** Keep commits small so a
  concurrent change lands as a short, local conflict.
- **Check shared files before editing.** Use `git log -5 -- <file>` and
  make the smallest edit that does the job if another worker changed it.
- **Land shared interfaces before dependent work.** Use a separate commit
  for a shared compiler annotation, runner, or kernel/init interface.
  Record what dependent work needs on the issue.

The coordinator owns assignment, integration order and publication. The
worker contract is `.agents/skills/coordinate/references/territory-worker.md`;
Claude Code loads it through `.claude/agents/territory-worker.md`. The
`coordinate` skill covers scheduling, audit, landing and handoff. Record
findings, dependencies and priority changes on the GitHub issues they concern.

### Situations only a long soak can meet

When a lane has to approximate a situation it cannot produce naturally --
by stopping a core in GDB, setting a flag, or forcing an ordering -- or a
failure turns out to need hours of load to recur, add a row to
`docs/SOAK_BACKLOG.md` and leave a one-line comment on GitHub issue #702.
Keep both current: drop or reword a row whose lane or premise has changed.
When #702 is carried out is the maintainer's decision; do not propose or
schedule it (maintainer, 2026-10-04).

### Cross-platform and shared-file conventions

The `kernel/` paths below have conventions that prevent the two platform
builds from drifting, whoever edits them. The root files named at the end are
edited by both roles and require frequent rebasing:

- `kernel/init/` holds the bodies both platforms run, and the per-platform
  `init.tkb` files call them once rather than carrying a copy:
  `contention_probes.tkb` (two-core contention probes), `boot_prologue.tkb`
  (everything before the first platform-specific step), `boot_memory.tkb`,
  `secondary_boot.tkb` and `ext2_fixture.tkb`. Add to the shared body; do not
  let an `init.tkb` regain an inline sequence. This is enforced rather than
  remembered: `scripts/check_platform_file_parity.py` compares identical
  inline runs of eight significant lines between the two platform trees, not
  only identical functions, which is what GitHub issue #517 was filed about
  after a 57-line probe sequence sat byte-identical in both while the check
  said PASS.
- A body shared this way is only shared if BOTH platforms still call it, and
  nothing in the compiler says so -- the two trees are never compiled
  together. What says so is the view: `kernel/tests/common/views/` is compared
  on both lanes, so a platform that stops running a shared fixture fails.
  Put the view under `kernel/tests/common/views/` when the evidence is not
  platform-specific.
- `kernel/tests/*/views/*.expected` mirror that one source, so their order
  cannot diverge; append in the order the probe body runs.
- `HISTORY.md` is `merge=union` in `.gitattributes`, so two entries added at
  the top merge without stopping a rebase. Check the seam after a merge that
  touched an existing entry.
- `Makefile`, `kernel/README.md`, and `SPEC.md` have no structural
  fix; frequent rebasing is the only mitigation.

Rebase onto the upstream `main` before starting an issue and after each
commit. `git fetch` and `git rebase` are yours to run and need no permission;
pushing goes only through the `land` skill (see the safety boundary below).
One commit's worth of conflict can be understood on the spot; twelve cannot.

## Required routing

Read the applicable nested guidance before editing these trees:

- `lib/AGENTS.md` for compiler synchronization, diagnostics, and target
  limitations.
- `kernel/AGENTS.md` for maintained kernel implementation rules.
- `kernel/arch/arm64/AGENTS.md` for AArch64 exception and return invariants.
- `kernel/models/AGENTS.md` for the TLA+ protocol models.

Use these cross-agent skills when the task matches. Codex reads the canonical
entrypoint under `.agents/skills/`; Claude Code has a matching entrypoint under
`.claude/skills/` that routes to the same instructions.

- `write-takibi`: before adding or substantially changing maintained `.tkb`
  code, including refinement, unsafe, bounds, variants, or trap questions.
- `add-takibi-test`: before adding, moving, or choosing a compiler,
  `linux_user`, QEMU, or hardware test.
- `debug-kernel`: before diagnosing a kernel hang, crash, boot failure,
  exception, intermittent failure, QEMU failure, or RPi5 hardware failure.
- `profile-qemu`: for QEMU/AArch64 PC-sampling or hot-spot measurement.
- `github-workflow`: for GitHub issue operations, Found-by selection, and
  issue-closing commits.
- `land`: to publish finished work -- rebase, a clean `make allcheck` on the
  rebased HEAD, and a push of exactly that HEAD when it is green. Run it
  without being asked each time an issue is finished.
- `defect-followup`: right after fixing any defect, before landing it --
  root cause, regression test, and prevention of the class.
- `contribute`: when the work ends in a pull request from a contributor
  instead of a land. It replaces `land` and `defect-followup` in that role:
  the contributor reports the defects met on the way, and the side that lands
  the change does the follow-up.
- `receive-pull-request`: when the maintainer names a pull request to queue,
  land or publish. Never merge one on GitHub.

At the end of a session the maintainer asks for the wrap-up in plain
language as a follow-up comment; answer that comment. There is no
end-of-session skill, and none is to be run or proposed (maintainer,
2026-10-04).

If UART remains responsive during a kernel failure, use DDB before adding
prints to scheduler, exception, IRQ, VM, or process paths. QEMU cannot validate
physical cache coherence, real interrupt timing, or hardware concurrency.

## Git and GitHub safety boundary

Agents stage and commit each completed unit without waiting to be asked.
Publishing is gated (maintainer, 2026-09-30): an agent pushes only by running
`scripts/land.sh` through the `land` skill. That pushes a fast-forward of
`main`, and only the exact commit a clean `make allcheck` passed after
rebasing onto origin main. Ready branches land through the land queue
(`scripts/land_queue.py`, `scripts/land.sh --queue`, #1852): one allcheck per
stack, and a plain single-branch land refuses while others are queued.
In a checkout that cannot publish (a fork, a clone without write permission,
or a runtime whose settings deny the land, as OpenCode's do), an agent offers
a branch only with `scripts/pr_submit.sh`, which pushes it to `origin` (the
fork, or in a direct clone a branch of takibi-lang/takibi other than `main`)
and opens the pull request (maintainer, 2026-12-28).
Never force-push, merge remotely, or push
anything else; a direct `git push` stays denied in the permission settings.
When the hardware lanes cannot run because a board is absent, stop and wait
for the maintainer rather than pushing on a lesser check. Use `gh` for GitHub
operations; do not use GitHub connectors or MCP tools.

Use the identity of the agent making the commit, applied only to the individual
`git commit` invocation. Never change repository or global Git identity:

- Codex: `OpenAI Codex <codex-agent@takibi.invalid>`
- Claude Code: `Anthropic Claude Code <claude-code-agent@takibi.invalid>`
- GitHub Copilot CLI: `GitHub Copilot CLI <copilot-cli-agent@takibi.invalid>`
- OpenCode: `OpenCode <opencode-agent@takibi.invalid>`

Every GitHub issue has a `Found-by:` field. A commit that closes an issue has a
`Found-by:` trailer and a `Protocol:` trailer (`no`, or `yes -- <broken
property>` when a multicore protocol property broke). Also record one for a
defect found and fixed within a single session. Use `github-workflow` for the allowed values and procedure.

Do not put live status such as "tracked in" or "completed by" issue references
in tracked files. `HISTORY.md` may record stable past events; current documentation must be correct without
GitHub access. `docs/KNOWN_INTERMITTENTS.md` is the third exception and the
narrowest: attributing a symptom to the issue that owns its diagnosis is the
whole content of a row, so an issue number there is the fact rather than a
status note about one. It stays correct without GitHub -- a triager reads a
symptom and gets a number -- and the one part that needs the network, whether
that issue is still open, is a `slowcheck` member. That is the one place a
build reaches GitHub, it is one request, an empty table makes none, and it is
why `make cicheck` needs `gh` authenticated.

A source comment may name a settled issue when it explains an enduring design
rationale, and that is the common and correct case. The exception is a comment
saying something is not done YET: that sentence stops being true when the
issue closes, and nothing announces the moment.
`scripts/find_stale_issue_workarounds.py` lists those, on demand. Run it
occasionally, not in a build -- it needs the network, its matching is prose
matching, and a hit is a question rather than a defect, since an issue closing
does not prove that this particular workaround became unnecessary. The same
run also reports a row of `docs/KNOWN_INTERMITTENTS.md` whose issue has
closed; that one is additionally a gate in `slowcheck`, because a table row
names one issue in a fixed column rather than making a prose claim, so the
answer is a verdict rather than a question.

## Takibi implementation summary

New maintained `.tkb` work starts with refinement types, and trap sites are
rejected by default.
Use refined bounds or explicit local narrowing for checked indexing; a
remaining bounds check means the proof is incomplete. A genuinely unknown
hardware or protocol bring-up may use the explicit baseline-then-harden
exception described by `write-takibi`.

Fallible operations return closed variants rather than integer or boolean
sentinels. Use `must_use variant` when ignoring the result must be rejected.
Callers match every outcome explicitly.

When language behavior changes, update `SPEC.md` and all affected maintained
callers in the same change. Use `add-takibi-test` to choose the correct test
tier.

## Testing and builds

Use the root Makefile for maintained surfaces:

```bash
make build              # compiler only
make test               # compiler unit tests
make langcheck          # the fast check gate, plus the ASCII scan
make slowcheck          # the checks that must wait on something real
make linuxbuild         # build native executable tests
make linuxcheck         # build and run native executable tests
make kernelbuild        # build QEMU and RPi5 kernels
make kernelcheck-qemu   # run maintained QEMU integration tests
make kernelcheck-rpi5   # run maintained RPi5 hardware tests
make kernelcheck        # run all maintained kernel tests
make cicheck            # every allcheck lane that touches no board
make cicheck-as-ci      # the same, under CI's core count and budget
make allbuild           # build every target without hardware execution
make allcheck           # run maintained checks, including RPi5 hardware
make clean
```

`cicheck` is allcheck minus `kernelcheck-rpi5`, derived from the same variable
so the two cannot drift, and named without `allcheck`/`hwcheck`/`kernelcheck`
in it because unlike those it touches no board. It is what
`.github/workflows/ci.yml` runs on every push and pull request, alongside
`make allbuild` for the cross-tree compile proof, as six parallel jobs
`make cicheck-lang`, `cicheck-models`, `cicheck-debug` (the debugger-driven
QEMU lanes), `cicheck-qemu`, `cicheck-racelong` and
`cicheck-race` (the race-window QEMU lanes, the two longest apart) whose union is cicheck, each setting up only the tools
its lanes use (#816; `scripts/check_ci_parts.py`). Each job fails once its own
work uses 75% of its time limit (`scripts/ci_time_budget.py`): split a part or
explain the growth rather than raising the limit. Toolchain setup counts only
up to its normal length; a job that is over only because setup was slow gets a
warning annotation (#2233).

`cicheck-as-ci` runs the same target pinned to four cores with one lane at a
time and CI's wider guest timeout, so a failure that only appears on a runner
can be reproduced here rather than by pushing again. It does not reproduce the
runner's per-core speed, so a green run of it is weaker evidence than a green
run of CI.

Hardware is deliberately not in CI. A hosted runner has no board, and a
self-hosted one here would take the board whenever the workstation came back
from being switched off -- which is when a person is about to use it. Run the
hardware lanes yourself, at a natural boundary of the work, as above.

Run `make allbuild` before the first commit of a compiler-affecting change. It
is the build-level proof that callers in different trees still compile; do not
replace it with a regex survey.

QEMU lane ports move as a block when `TAKIBI_SESSION` names this checkout, so
several clones can run lanes at once in one host network namespace. The block
is claimed under that name in the registry the containers share, the defaults
in the runners and the Makefile remain the single-session numbers, and a tree
with no `TAKIBI_SESSION` uses them unchanged. `TAKIBI_QEMU_PORT_OFFSET` pins an
offset explicitly. The interactive shell lane prints the forwarded URL it ended
up with; `scripts/qemu_session_ports.sh` documents the mechanism.

A build-level negative control must prove independently that the command exited
nonzero and that output contains the expected diagnostic. Prefer an in-process
compiler rejection test when the build system is not itself under test.

Detailed test-tier rules live in `add-takibi-test`. Detailed kernel commands
live in `kernel/README.md` and the relevant debugging skill. The Makefiles are
authoritative for the current target graph.

## Repository map

- `lib/`: compiler library. See `lib/AGENTS.md`.
- `bin/`: the `takibi` CLI; its usage string is the authoritative flag list.
- `test/`: Alcotest compiler tests.
- `kernel/`: maintained standalone kernel. See `kernel/AGENTS.md`.
- `linux_user/`: maintained native executable tests.
- `scripts/`: build checks and test or hardware runners.
- `docs/`: durable current technical knowledge.
- `img/`: project images.

`docs/BUILD_CHECKS.md` is the complete build-check inventory.
`docs/KNOWN_INTERMITTENTS.md` is what a red lane is looked up in before it is diagnosed.
`scripts/check_agents_paths.py` verifies that paths named here exist and that
the inventory names every check in `scripts/`, in either language.

A check's NAME says which lane runs it, and both lanes are globs, so adding a
check is adding a file:

- `check_<subject>.py|sh` reads tracked files and nothing else. `make
  langcheck` runs it under `CHECK_TIMEOUT_SECONDS`, and a member that waits is
  killed rather than tolerated. `check_<subject>_controls` is the same lane;
  the suffix says the file verifies a check rather than the product, and
  dispatch never reads it.
- `slowcheck_<subject>.py|sh` waits on something real -- a pty, a lease, a
  lock, a port registry. `make slowcheck` runs it, no aggregate skips it, and
  nothing else waits behind it.
- `buildcheck_<subject>.py` must be handed a linked ELF or a built kernel, so
  it runs from the rule that produces one. It is in neither glob.

The bound is a membership rule, not an estimate. A check that cannot finish
inside it has changed category and is renamed or investigated, never given a
bigger number -- the same discipline the boot-duration bound carries. GitHub
issue #526 is what this replaced: a hand-listed gate of forty-eight
invocations in which one wall-clock control held CI red for nine consecutive
runs, gating `allbuild` for several of them so no kernel lane ran at all.

## Working conventions

- Prefer idiomatic OCaml and `Map.Make(String)` over `Hashtbl`.
- Do not add the `base` package; it causes friction with LLVM bindings.
- Explain Takibi and OCaml changes in terms useful to an OCaml beginner.
- Write a leading comment for a new source file; keep directory maps coarse.
- Never let a generator's only source for hand-written content be the file it
  is about to overwrite. Once that file is gitignored or removed by `make
  clean`, the fallback path becomes the sole source and can emit a placeholder
  silently. Split such a file into a tracked hand-written part that includes a
  generated part holding only the derivable content, and add a build-time check
  that the generated output is not degenerate.
- When a settled design decision or root-cause conclusion belongs to an
  existing GitHub issue, record an English ASCII summary using
  `github-workflow`. Do not guess or open an unrelated issue.

## Toolchain

The repository uses OCaml 5.4.0, dune, menhir, LLVM 20 OCaml bindings,
`llvm-mc-20`, `ld.lld-20`, `qemu-system-aarch64`, and `gdb-multiarch`.
Stock host GDB is not an AArch64 substitute in this environment.
