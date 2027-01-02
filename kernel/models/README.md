# Kernel protocol models

TLA+ models of the kernel's shared-state protocols. A model
checks a design before the change that implements it; it is not kept in
lockstep with the implementation, and it is not proof that the Takibi code is
correct. What ties the two together is the table below and the review of a
change against it.

Run every model with:

```bash
make modelcheck
```

It fetches the pinned tools on first use (`scripts/fetch_model_tools.sh`,
Java 21 required). It is a lane of `make allcheck` and `make cicheck`.
TLC jobs run concurrently with a private JVM temporary directory per job
(`scripts/run_tlc.sh`), because the pinned resolver extracts standard
modules to fixed basenames and deletes them on JVM exit. Apalache jobs
likewise have separate output directories.
Every model-check JVM (TLC, Apalache, the trace validators) is pinned to one
CPU's worth of threads (`-XX:ActiveProcessorCount=1`, one parallel and one
concurrent GC thread; GitHub issue #1598), so its CPU seconds, which the lane
budget sums, do not grow with host load; `scripts/check_model_jvm_pin.py`
keeps the copies in step.

For a Linux workstation trial, opt in explicitly:

```bash
MODELCHECK_MEMORY_ADMISSION=1 make modelcheck MODELCHECK_JOBS=2
```

The existing job count remains the maximum. Before starting each job, the
queue reads Linux `MemAvailable` and `MemTotal` and requires at least 30%
available after reserving 6144 MiB for the new job and for each live job.
Holding the reservations until jobs exit covers delayed JVM growth at the
cost of counting some resident memory again. The target governs admissions
and cannot bound later growth, other programs, or independent model runs.

`MODELCHECK_MEMORY_TARGET` sets the trial used-memory target as an integer
percentage (default 70). `MODELCHECK_MEMORY_RESERVE_MIB` changes the per-job
reservation. An idle queue fails after `MODELCHECK_MEMORY_IDLE_SECONDS`
(default 60) without capacity. An unavailable memory signal stops admission
and lets live jobs finish, retaining their exit receipts. The report prints
peak sampled use, peak active jobs, and elapsed queue time. The default and
CI use the existing fixed-width queue.

## How the models are written

Plain TLA+, not PlusCal, with Apalache type annotations (`\* @type: ...;`
comments) from the first line. TLC checks every model over its whole state
space, safety and liveness. Apalache type-checks it and runs a shallow check,
so a model can move to Apalache, whose symbolic search scales past what TLC
can enumerate, without a rewrite.

Each action is one indivisible protocol step. In the process models that is
one critical section under the process-run lock; in the DMA model it is one
guarded slot exchange, submission, completion observation, or confirmed
reset. A window between actions is a place where another participant can
act. That is the whole point of writing the model: #550's defect is such a
window.

Every model has two variants, fixed and unfixed, selected by a constant. The
unfixed one must violate its property, or the model has stopped modelling the
defect it was written for, and `make modelcheck` fails.

A passing variant must also have used all of itself. Every TLC run reports
per-action coverage (`-coverage`), and `scripts/model_coverage.py` fails
`make modelcheck` when a run that explored the whole state space never took
an action of its next-state relation: an invariant that holds because the
step that could break it never runs proves nothing (GitHub issue #802; #778
found every emitted protocol model holding `held = {}`). An action dead by
design in one variant -- a step only a faulty design takes -- is listed in
`coverage_allow.txt` with its reason; a stale entry is an error too. Do not
allow-list a path the model claims to check: make it reachable, as
StackOwnership's `other` variant does for `CloneReschedule`.

## Where one model ends and the next begins

A model is one **protocol**: a piece of shared state together with the
actions that touch it under one discipline -- one lock, one ownership rule.
Not one issue: an issue usually adds a slice or a variant pair to the model
of the protocol it changes, and opens a new model only when the state it
touches belongs to no existing one.

- **Candidates, from the kernel as it stands:** wait and wake per wait reason
  (the decide-then-sleep window); stack ownership and movement (Migrate, idle
  entry and leave); ext2 mutation against counted readers; connection close
  against the reference count; a signal taken and restored across a call
  restart.
- **Size.** TLC must still cover the whole state space in seconds to
  minutes. Leave out what the property does not depend on, and say in the
  action table's "dropped" column why leaving it out is safe (below).
- **Two protocols in one model** only when a defect actually crosses the
  boundary between them. Model that interaction; do not merge the two whole.
- **Every model carries a variant pair** for the defect or design decision
  that motivated it: the fixed variant holds, and the unfixed one violates
  the property for the stated reason. `make modelcheck` enforces both.
- **Where to look for the next property:** commits whose `Protocol:` trailer
  says `yes -- <property>`, indexed by the `protocol` issue label. Each one
  names a property phrased so it can be checked.

## Wait4Block.tla -- the wait4 ChildExit window (#550)

Two cores; a parent, two children, and one other runnable process (two
children since #1370: the parent's wait4 names one of them, or either for
-1, chosen at Init, and `PIDGUARD` is the exit's wait4_pid comparison).
Since #726
the parent can also be sent a signal it catches; `SIGRECHECK` is the
publication's re-check of a pending one, as `RECHECK` is of the zombie.
Since #628 a handler also runs at the return to EL0 from a timer interrupt
(`IRQDELIVER`), except at the wait4 SVC a wake rewound it to (`IRQSKIPSVC`).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Wait4Decide` | `syscall_wait_child` | the zombie check and the decision to block, under one hold of the run lock (#571) | the pid, the status copy, the rusage zero-fill before the decision (#1314) and ECHILD -- irrelevant to `NoLostWakeup`: none of them changes which process is Blocked or Exited; ext2 reader admission -- irrelevant to `NoLostWakeup`: `syscall_wait_child` does not take that wait | `0c4d3a105d7c` |
| `Wait4Block` | `kernel_process_block_to_idle`, `kernel_process_block_reserved` | the Blocked publication, with the switch to the reserved successor or to idle, in one critical section; `RECHECK` is the zombie re-check there | the successor's reservation, an earlier critical section of `kernel_process_block_current` -- irrelevant to `NoLostWakeup`: it marks a Ready record Running, which no other core takes, and the zombie re-check runs after it, in the hold that publishes Blocked; activation preparation, between the two holds -- irrelevant to `NoLostWakeup`: it changes no process state | `7ee10197ac65` |
| `ChildExit` | `kernel_process_child_exit` | a child becomes a zombie and wakes the parent only if the parent is Blocked in ChildExit and, with `PIDGUARD`, waits for that child or for any (#1352, #1370) | zombie draining -- irrelevant to `NoLostWakeup`: it reaps the exiting child's own children, never this parent or this child; SIGCHLD -- irrelevant to `NoLostWakeup`: it makes no process Blocked or Exited, and only such a step can break the property; CPU-time accounting (#1309) -- irrelevant to `NoLostWakeup`: it adds to counters under the run lock and changes no state; a process asleep in the kernel is not taken as the successor (#1768) -- irrelevant to `NoLostWakeup`: it only changes placement after the parent wake; the direct parent start -- modelled elsewhere: `StackOwnership.ChildExitStart` | `7de176229276` |
| `Wait4Resume` | `kernel_syscall_wait4_deliver` | the woken parent reaps the child whose exit woke it | the user-memory status write -- irrelevant to `NoLostWakeup`: it runs after the reap, when the child is no longer Exited | `1ae5dbfa0437` |
| `SendSignal` | `kernel_process_signal_deliver_to`, `kernel_process_signal_deliver_traced`, `kernel_process_signal_deliver_thread`, `kernel_process_signal_wake` | a caught, unmasked signal becomes pending, and a parent Blocked in wait4 is woken in the same critical section to rerun the call | which signal, the sender, siginfo and SA_RESTART -- irrelevant to `NoSleepWithSignal`: only whether a caught signal is pending, and whether the parent is Blocked, decide it; terminating signals -- modelled elsewhere: `TickWake.SignalWake`; a signal sent to one thread, and the choice of the thread that takes one -- irrelevant to `NoSleepWithSignal`: the model's parent has one thread; a sigwait's take, and the waits a signal does not end -- irrelevant to `NoSleepWithSignal`: the model's parent sleeps in wait4, which a signal ends | `3b99e3ce3868` |
| `TickDeliver` | `kernel_signal_return_deliver`, `kernel_signal_return_deliver_selected`, `signal_deliver`, `signal_resumes_at_svc`, `kernel_process_current_caught_signal_take` | a return to EL0 (signal_deliver's ReturnToUser entry, #1000) takes a pending caught signal and enters its handler, unless the parent resumes at its wait4 SVC | a frame that cannot be written and a pending terminating signal, which end the process there instead (#949) -- modelled elsewhere: `StackOwnership.ChildExit`; a refused reserved TCP wait registration in the selected terminating reap, which puts the fatal signal back pending and resumes the unchanged frame (#1481, D1) -- irrelevant to `SignalWakeEndsWait`: the process resumes as if no signal had been taken, and its next return to EL0 takes it again; returns through `el0_context_resume` from a syscall -- irrelevant to `SignalWakeEndsWait`: they resume after the SVC, at "done", or at it, where the rule is the same; the take at the return of rt_sigsuspend -- irrelevant to `SignalWakeEndsWait`: the process is in another call than wait4 | `e950e97f3bd4` |
| `Preempt` | `kernel_process_timer_schedule`, `kernel_process_schedule_reserved`, `kernel_process_tick_leave_excluded` | the timer takes a process off its core (`kernel_process_schedule_reserved` also makes the reserved successor current in the same hold, a `Dispatch`), never inside the parent's wait4 syscall while `KERNEL_PREEMPTIBLE` is 0; with `PREEMPTIBLE` (the #638 flip) also between the decision and the Blocked publication, and the `preemptible` variant passes | the test-only spread rendezvous -- irrelevant to `NoLostWakeup`: it changes affinity before scheduling and observes an existing leave, without changing a wait or wake; the reservation that `kernel_process_schedule_reserved` commits or gives back, and the affinity of the process it excludes -- irrelevant to `NoLostWakeup`: neither changes which process is Blocked or Exited | `89caad43b8f7` |
| `Dispatch` | `kernel_process_secondary_start`, `kernel_process_schedule`, `kernel_process_block_current` | an idle core takes a Ready process (`kernel_process_block_current` reserves a blocking process's successor the same way) | the commit, a later critical section than the reservation these three make -- irrelevant to `NoLostWakeup`: between the two the record reads Running with no core current, so `RunningMatchesCores` is stated over the pair, and no core takes it, no wake is lost on it; affinity -- irrelevant to `NoLostWakeup`: it only forbids some dispatches, and the model already allows each one it forbids; the debugger-armed starvation injection of the busy-pair control -- irrelevant to `NoLostWakeup`: like affinity it only forbids some dispatches; the boot gate that lets only the boot core take the first process after main() hands off (#831) -- irrelevant to `NoLostWakeup`: like affinity it only forbids some dispatches; stack ownership -- modelled elsewhere: `StackOwnership.Reserve` | `9fc90dd7e8f6` |

The kernel state behind the model, checked against the compiled kernels
(`docs/MODEL_STATE_CHECK.md`, #2141):

| Variable | Kernel state | Changed in |
| --- | --- | --- |
| `state` | `ProcessStateCell.value` | hold of `ProcessRunGuard` |
| `current` | `ExecutionState.current_handle`, `ExecutionState.current_live` | hold of `ProcessRunGuard` |
| `wait` | `ProcessWaitDecision.reason` | hold of `ProcessRunGuard` |
| `sig` | `ProcessSignals.pending_signals`, `ProcessRunPart.own_pending`, `ProcessRunPart.signal_mask` | hold of `ProcessRunGuard` |
| `woke` | none: ghost, for `SignalWakeEndsWait` | - |
| `target` | `ProcessWaitPart.wait4_pid` | hold of `ProcessRunGuard` |
| `waker` | `ProcessStateCell.value` | hold of `ProcessRunGuard` |
| `answer` | none: ghost, for `WakeAnswersTarget` | - |

| Accessor | Why its callers are the writers |
| --- | --- |
| `execution_current_set_handle` | the one store of the current handle; the caller decides which process is current |
| `execution_current_set_live` | the one store of the current live bit; the caller decides whether the core has a current process |
| `execution_current_set_live_here` | takes the run lock around the one store; the caller decides |
| `scheduled_process_block` | a transition on a `Running` token; the caller decides to block |
| `scheduled_process_yield` | a transition on a `Running` token; the caller decides to give the process up |
| `scheduled_process_wake` | a transition on a `Blocked` token; the caller decides what woke it |
| `scheduled_process_wake_keeping_wait4` | a transition on a `Blocked` token, keeping the wait4 continuation |
| `scheduled_process_exit` | a transition on a `Running` token; the caller decides to exit |
| `scheduled_process_exited_take` | takes an `Exited` record for one reaper; the caller decides to reap |
| `scheduled_process_cancel_clone` | a transition on a `Constructing` token; the caller decides the clone failed |
| `scheduled_process_finish_clone` | a transition on a `Constructing` token; the caller installs the child's frame |
| `scheduled_process_publish` | the new record becomes `Constructing`; the caller is creating it |
| `scheduled_process_start_publish` | a transition on a `Ready` token; the caller decides to start it |
| `scheduled_process_start_on` | a transition on a `Ready` token; the caller decides to start it |
| `scheduled_process_start_observed` | the same start with its queue removal and note; the caller decides to start it |
| `scheduled_process_probe_start` | the same start for a probe's own process; the probe decides |
| `kernel_process_yield_handle` | yields the process a handle names; the caller decides which one |
| `scheduled_process_record_reset` | writes a record free before its removal; the caller decides to remove |
| `scheduled_process_slot_remove` | zeroes and frees a record; the caller decides to remove |
| `process_pool_alloc_held` | zeroes a new slot that nothing names yet; the caller is creating a record |
| `process_wait_decision_set_reason` | the running process's unlocked store of its own pending reason; the caller decides the reason |
| `taken_signal_take_own` | the take of a signal sent to one thread; the caller decides which signal it takes |

| Writes with no action | Variables | Why it needs none | Reviewed |
| --- | --- | --- | --- |
| `kernel_process_exit_waiter_probe` | `state`, `wait` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `d8636d82382f` |
| `fd_refcount_contention_probe` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `32b14497ba4b` |
| `kernel_process_clone_unselectable_probe` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `0c057cede87c` |
| `kernel_process_probe_run_to_exit_locked` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `c72f40f7ab51` |
| `kernel_process_ready_order_probe` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `d6033669baf4` |
| `scheduled_process_probe_cycle` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `8bad760002d7` |
| `scheduled_process_probe_cycle_locked` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `07148f93d2df` |
| `scheduled_process_probe_publish_ready` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `5e51310f3cef` |
| `scheduled_process_probe_root_acquire` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `8efd02b475d5` |
| `scheduled_process_probe_root_release` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `eb2320593c56` |
| `scheduled_process_probe_second_reaper` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `cd217f16e1dc` |
| `scheduled_process_probe_start_and_yield` | `state` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `2e5f89773c44` |
| `kernel_process_exit_continuation_probe` | `state`, `current` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `4d74ec5b6e84` |
| `kernel_process_fanout_probe` | `current` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `116628f12c5f` |
| `kernel_process_scheduler_probe` | `current` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `b01695f52783` |
| `kernel_process_execution_observation_probe_held` | `current` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `0bbd5f9803eb` |
| `scheduled_process_probe_slot_release` | `state`, `sig`, `wait`, `target` | irrelevant to `NoLostWakeup`: a boot probe or contention fixture on records it made itself, which stand for no model process | `6f67d30988d5` |
| `kernel_process_boot_handoff` | `state`, `current`, `wait`, `sig`, `target` | irrelevant to `NoLostWakeup`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `1e984858b048` |
| `kernel_process_execution_reset` | `current` | irrelevant to `NoLostWakeup`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `cebf5ff911a3` |
| `kernel_process_init_publish` | `state` | irrelevant to `NoLostWakeup`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `02268bc9df4d` |
| `kernel_process_start_handle` | `state` | irrelevant to `NoLostWakeup`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `a2438dd16ffe` |
| `scheduled_process_alloc_boot_thread` | `state`, `wait`, `sig`, `target` | irrelevant to `NoLostWakeup`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `fcb02cd5820c` |
| `scheduled_process_release_every_process` | `state`, `wait`, `sig`, `target` | irrelevant to `NoLostWakeup`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `86bf1760af24` |
| `scheduled_process_alloc_pending` | `state` | irrelevant to `NoLostWakeup`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `a8f87f91a9e8` |
| `scheduled_process_alloc_abandon` | `state`, `wait`, `sig`, `target` | irrelevant to `NoLostWakeup`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `7811c3c2340c` |
| `scheduled_process_alloc_finish` | `state`, `wait`, `sig`, `target` | irrelevant to `NoLostWakeup`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `7069211abf09` |
| `scheduled_process_alloc_unpublished` | `state`, `wait`, `sig`, `target` | irrelevant to `NoLostWakeup`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `ed34200f216c` |
| `scheduled_process_reap_remove_record` | `state`, `wait`, `sig`, `target` | irrelevant to `NoLostWakeup`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `a8e2011723f4` |
| `scheduled_process_retired_stack_take` | `state`, `wait`, `sig`, `target` | irrelevant to `NoLostWakeup`: it zeroes the record that only held a listed stack (#2738), which stands for no process of the model | `a866319df330` |
| `process_signal_state_reset` | `sig` | irrelevant to `NoSleepWithSignal`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `c7e11b067440` |
| `thread_group_hold` | `sig` | irrelevant to `NoSleepWithSignal`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `2fe1fa8e43a3` |
| `kernel_process_clone_begin` | `state`, `current`, `sig` | irrelevant to `NoLostWakeup`: it creates a child outside the processes `Init` starts with and hands it the core, from a caller in its clone syscall and not in wait4 | `e2181b5223d1` |
| `kernel_process_clone_context_install` | `state` | irrelevant to `NoLostWakeup`: the clone's parent gives the core to its child, from its clone syscall and not from wait4, as `Preempt` and `Dispatch` would | `1c2a99c583bb` |
| `kernel_process_clone_rollback` | `state`, `current` | irrelevant to `NoLostWakeup`: a clone that fails gives the parent back as current and removes the child, the state before the clone | `dbc7eb32afbc` |
| `kernel_process_secondary_start_reserved` | `state`, `current`, `wait` | modelled elsewhere: `Dispatch` | `505bab0ea50f` |
| `kernel_process_schedule_reserved` | `wait` | irrelevant to `NoLostWakeup`: it settles the wait record of the successor, which a wake had already made Ready | `78842ee28776` |
| `kernel_process_schedule_cancel_reserved` | `state` | irrelevant to `NoLostWakeup`: it gives back a successor reservation that never ran, to `Ready`, where `Dispatch` found it | `a36b5532a0db` |
| `kernel_process_exit_reserved` | `state`, `current`, `wait` | modelled elsewhere: `Dispatch` | `2b64b81965bb` |
| `kernel_process_ext2_drain_land` | `state` | irrelevant to `NoLostWakeup`: a resuming record becomes plainly Running, the same model state | `76f020f156ec` |
| `kernel_process_migrate_current` | `current` | modelled elsewhere: `Preempt` | `b91a7b47786e` |
| `kernel_process_core0_leave_excluded` | `current` | modelled elsewhere: `Preempt` | `af76efc3e33f` |
| `kernel_process_stack_idle_yield` | `state` | modelled elsewhere: `Preempt` | `50f25d3f4acc` |
| `kernel_process_current_set_pending_block` | `wait` | modelled elsewhere: `Wait4Decide` | `36df101d9802` |
| `kernel_process_current_set_pending_block_locked` | `wait` | modelled elsewhere: `Wait4Decide` | `46a28c18afeb` |
| `kernel_process_current_prepare_child_wait` | `wait`, `target` | modelled elsewhere: `Wait4Decide` | `6bff89eccd54` |
| `kernel_process_current_signal_interrupt` | `wait` | modelled elsewhere: `Wait4Decide` | `b8560465e0cf` |
| `kernel_process_current_clear_deadline` | `wait` | irrelevant to `NoLostWakeup`: the running process clears its own reason after a sleep that was not wait4, and a Running process is never woken | `a6303bebcffd` |
| `kernel_process_ext2_keyed_wake` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `c26ea407517c` |
| `kernel_process_ext2_wake` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `5d1040d008e0` |
| `kernel_process_futex_wake` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `7dfc6245a589` |
| `kernel_process_keyed_wake_one` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `defaa247cf11` |
| `kernel_process_pipe_wake` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `d2d99a4d5753` |
| `kernel_process_poll_wake_locked` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `8018f3ac2d8b` |
| `kernel_process_terminal_settings_wake` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `77bf0ba13e66` |
| `kernel_process_uart_tx_wake_all` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `c2e2ab0ea925` |
| `kernel_process_uart_wake` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes only a process Blocked on the device, lock or key it serves, and the model's parent blocks only in wait4 | `2df821e0e6a0` |
| `kernel_process_tick_wake_one` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes a record on a tick wake list, which a parent Blocked in wait4 is never on | `5fd1b5bec150` |
| `kernel_process_wait4_wake_threads` | `state`, `wait` | irrelevant to `NoLostWakeup`: it wakes the other threads of the parent's group, and the model's parent has one thread | `4c6757bd6098` |
| `kernel_process_reap_claim` | `state` | modelled elsewhere: `Wait4Decide` | `83ca88b9fc64` |
| `kernel_process_current_set_signal_mask` | `sig` | irrelevant to `NoSleepWithSignal`: a process changes only its own mask, so never while it sleeps in wait4, and a pending signal it unmasks is that signal arriving at a Running process | `52dabf0f7e38` |
| `kernel_process_current_suspend_mask_install` | `sig` | irrelevant to `NoSleepWithSignal`: it swaps the running process's own mask around a suspend or a poll, never around wait4 | `51df403fa1ac` |
| `kernel_process_current_suspend_mask_restore` | `sig` | irrelevant to `NoSleepWithSignal`: it swaps the running process's own mask around a suspend or a poll, never around wait4 | `a52a30ba5578` |
| `kernel_process_current_set_signal_action` | `sig` | irrelevant to `NoSleepWithSignal`: it drops a pending signal whose action is now to ignore it, and the model's signal is caught | `1b5fc519f364` |
| `kernel_process_signal_forget` | `sig` | irrelevant to `NoSleepWithSignal`: it drops a pending signal whose action is now to ignore it, and the model's signal is caught | `d9ce183b8e10` |
| `kernel_process_current_signal_take` | `sig` | irrelevant to `NoSleepWithSignal`: sigwait consumes a signal for the running process, which only shrinks what is pending | `e6c0c82b57c5` |
| `kernel_process_current_termination_signal_take` | `sig` | irrelevant to `NoSleepWithSignal`: it consumes a terminating signal for the running process, which then exits, so what is pending only shrinks | `a8a52ebcedec` |
| `taken_signal_restore` | `sig` | irrelevant to `SignalWakeEndsWait`: it puts back a signal the running process took and could not deliver, and that process is not asleep and takes it again | `b5715ebb8b5b` |
| `kernel_process_thread_kill` | `sig` | irrelevant to `NoSleepWithSignal`: it raises SIGKILL for a sibling thread, which no handler catches | `ba0b1975e83a` |
| `kernel_process_exec_take` | `sig` | irrelevant to `NoSleepWithSignal`: a running leader takes its own SIGKILL mark off, and one signal less is pending | `7cfe7c20566b` |

What the writes modelled elsewhere are:

- `Dispatch` is two critical sections in the kernel. `kernel_process_block_current`,
  `kernel_process_schedule` and `kernel_process_secondary_start` reserve a
  Ready record by marking it `Running`; `kernel_process_block_reserved`,
  `kernel_process_schedule_reserved`, `kernel_process_secondary_start_reserved`
  and `kernel_process_exit_reserved` later make it current, or give it back.
- `Preempt` of a process its affinity excludes is two critical sections:
  `kernel_process_migrate_current` or `kernel_process_core0_leave_excluded`
  drops it from the core, and `kernel_process_stack_idle_yield` marks it Ready.
- `Wait4Decide` covers the running parent recording the reason it is about to
  block on and the pid it names, and the Block return that withdraws it for a
  signal. `kernel_process_reap_claim` is the reap that `Wait4Decide` and
  `Wait4Resume` take in one step, claimed in a later critical section.

Properties:

- `NoLostWakeup` (safety): the parent is never Blocked while a child it
  waits for is a zombie. The unfixed variant violates it in four steps: decide, child exits,
  block.
- `NoSleepWithSignal` (safety, #726): the parent is never asleep in wait4
  while a signal it catches is pending. The `sigunfixed` variant violates it
  in four steps: decide, signal sent, block. `Wait4Decide` stands for the
  decision and its Block return (`syscall_block_interrupt`), which answers
  EINTR; the gap between those two is the one `Wait4Block` re-checks.
- `SignalWakeEndsWait` (safety, #628): a wait4 a signal woke is never asleep
  again. The `svcunfixed` variant, which takes the signal at the rewound SVC,
  violates it: the handler runs and the rerun sleeps.
- `Wait4Finishes` (liveness, TLC only): wait4 eventually completes, under the
  fairness the kernel's scheduler rotation provides.
- `SignalRuns` (liveness, TLC only, #628): a pending caught signal is
  eventually handled, by a parent that makes no syscall too. The
  `irqunfixed` variant, with no delivery at the interrupt return, loses it.
- `WakeAnswersTarget` (safety, #1370): a wait4 that names a child answers
  only that child, and only that child's exit wakes it. The `pidunfixed`
  variant, whose exit wakes a parent waiting for the sibling (the kernel
  before #1352), violates it: wait4(k1) answers k2.
- `TypeOK`, `RunningMatchesCores`: bookkeeping sanity.

## StackOwnership.tla -- kernel stacks across switch, exit and idle

Two cores; a parent and the child it clones. A core's logical current
process and the stack it physically stands on are separate variables, as
they are in the kernel, and `owner` records each process stack's physical
owner. The cores, the processes and who is whose child (`ParentOf`) are
constants, and no action names a process: the model's own runs set them to
two cores and "parent" and "child", and the trace check below sets them to
the cores and processes of a real run (#606, stage 2).

Each action is one hold of the process-run lock where the kernel really
takes one, which GitHub issue #606's trace of real runs is what showed.
An interrupt from EL0 releases the interrupted process's stack on entry
and takes it back on return (`interrupted` remembers which cores are inside
one). Three kernel sequences are two holds: a switch reserves its successor
(Ready to Running, `reserved`) and commits it as current after preparing
the address space unlocked; a clone makes the still-Constructing child
current and finishes it later; a process leaving its core stops being
current first and is made Ready on the idle stack afterwards.

Three constants re-introduce three past defects: the two #601 asked the
model to find, and one #609 introduced. Each is one variant, and `make
modelcheck` requires each to fail:

- `EXIT_IDLES = FALSE` is 08df64c6's deadlock. After an exit, core 0
  waited for a successor while it still stood on the zombie's stack. The
  only successor was the parent, which could not start while that stack
  was owned. TLC reports `Deadlock reached`. Apalache reports a deadlock
  only when every run of some length is stuck, so this variant is TLC's to
  find, and Apalache only shows that it runs.
- `LEAVE_CHECKS_STACK = FALSE` is 765a27af's lost child. A process leaving
  its core hands back whatever stack the core stands on. A clone child's
  first return stands on its parent's, so the parent was made Ready and the
  child was lost. TLC and Apalache both report `RunningMatchesCores`, in
  three steps: clone begin, clone finish, the child's leave.
- `WAKE_START_CHECKS_STACK = FALSE` is #609's shared stack. Once wait4 ran
  on a peer, a parent could block there, publishing Blocked while that peer
  still stood on its stack. The child's exit on core 0 woke the parent and
  started it at once, on the same stack. TLC and Apalache both report
  `StartsOnFreeStack`, in eight steps: clone begin and finish, switch, the
  parent reserved and committed on the other core, switch, block, exit.

A fourth constant is the design #992 (#638 stage 3) adds before any EL1
switch exists: `PREEMPT_EL1_KEEPS_STACK = FALSE` releases a preempted
process's stack at the EL1 entry, as the lower-EL entry releases it
(`InterruptDepart`). The tick at EL1 interrupted code on that very stack,
so another core can then take the process and its stack while this core
still runs on it. TLC reports `StackSafety`; Apalache's shallow run, given
`CoreInvariants` only, shows that it runs.

A fifth constant is the stage 8 land's idle-loop stop (#638, #1381).
`idleRaised` is each core's idle-stack preempt word: the idle loop's start
(`kernel_process_secondary_start`, the idle disjunct of `Reserve`) raises a
span there and resumes the process without ending it, and each idle entry
(`IdleEnter`, `LeaveComplete`, `TickLeave`, through their
`kernel_idle_*_reenter`) resets it; the boot entry's reset is `Init`. The
reset is core-local and unlocked, but nothing reads the word between the
locked hold and the loop, so it folds into the entry's action.
`TICK_IDLE_RESETS = FALSE` drops the reset from `TickLeave`, as
`kernel_idle_tick_reenter` once did, and TLC reports `IdleWaitsUnraised` in
seven steps: nap, idle entry, the idle start's reserve, commit, switch,
interrupt from EL0, tick leave. Apalache's shallow run shows only that it
runs. `stands = Idle` stands for both the idle and the IRQ stack, so the
IRQ stack's word is a variable of its own.

A sixth constant is #1382. `irqRaised` is each core's IRQ-stack preempt
word: a `Reserve` inside an interrupt taken from EL0 (the tick's
`kernel_process_schedule`) raises a span there, and the switch it leads to
resumes the successor without ending it. The generated `exception_entry`
with a `dispatch_stack` zeroes the word when the entry is not nested
(`InterruptDepart`); a nested entry keeps it, since the handler it
interrupted still holds its regions. `IRQ_ENTRY_RESETS = FALSE` drops the
reset, and TLC reports `IrqEntersUnraised`. Apalache's shallow run shows only
that it runs. The EL1 entry resets the same word, but the model's
`PreemptEL1` reserves from a settled core, where the model cannot tell a
tick from a syscall, so its raise is not modelled.

A fourth configuration widens the model rather than breaking it. Variant
`other` adds a third process to `Procs`, Ready from the start. With only the parent and the child no process is ever free to be
reserved while the child first runs on its parent's stack, so
`CloneReschedule` was never enabled and the safety invariants held over it
vacuously; `make modelcheck`'s coverage check found that (#802). The
variant checks `ChildReaped` too (#803), which needed the model to say what
the kernel's scheduler already gives: no process is starved (per-process
strong fairness on `Reserve`), a running process asks for a successor only
once it runs on its own stack or inside an interrupt taken from it (or at
a clone child's first return), and an interrupt that switched returns to
the successor rather than staying inside the outgoing process's interrupt.
Without them TLC found a third process taking every turn, and a child
preempted on each turn before it ever reached EL0 -- behaviours of the
model, not of the kernel.

Apalache runs `other` at length 4, not the model's 6 (#1587): TLC
exhausts its whole state graph (2346 distinct states, depth 18, no depth
bound), so the shallow Apalache run only shows that the variant runs, and
at length 6 it was the slowest model job (about 220 s).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `CloneBegin` | `kernel_process_clone_begin` | the child becomes the core's current process while still Constructing; the core stands on the parent's stack | the Restart arm (#2401) -- irrelevant to `StackSafety`: it creates no child and the core stays on the parent's stack with the parent current; fork's fd, VM and inherited session copies -- irrelevant to `StackSafety`: they touch no kernel stack and no core's current process | `e2181b5223d1` |
| `CloneFinish` | `kernel_process_clone_context_install` | the child is Running and the parent Ready, in a later hold | nothing | `1c2a99c583bb` |
| `SwitchComplete` | `kernel_process_stack_switch_complete`, `kernel_process_selected_el0_stack_switch_complete`, `kernel_process_ordinary_complete`, `kernel_process_stack_switch_take`, `kernel_process_stack_switch_claim` | the physical handoff at exception return or ordinary continuation landing: release the stack stood on, own the current process's | the deferred reap it runs after the release -- modelled elsewhere: `Wait4Reap`; the selected EL0 terminating reap, which may park on a TCP lock through the reserved idle departure before the zombie (#1481) -- modelled elsewhere: `StackOwnership.ChildExit`; the signal handler it enters last, for an El0 frame only (#992: an El1 frame skips it, the signal waits for the next EL0 return) -- modelled elsewhere: `Wait4Block.TickDeliver`; the `kernel_activity` word parked and loaded at the handoff (#1322) -- irrelevant to `StackSafety`: a diagnostic byte under the run lock, it moves no stack; the preempt count of the stack it lands on, reset there and checked zero first for an El1 frame (#638 slice 3) -- irrelevant to `StackSafety`: a word on that stack's own run, written only by the task standing on it, it moves no stack; the priority-mask shadow, which an El1 resume stops on if masked (#638 stage 9, option D) -- irrelevant to `StackSafety`: a per-CPU mask word, read before any stack moves, it moves no stack; the real window's cross-CPU resume count on an El1 resume (#638 stage 9) -- irrelevant to `StackSafety`: a per-CPU flag and a counter, it moves no stack | `0242ebd075f7` |
| `Reserve` | `kernel_process_schedule`, `kernel_process_secondary_start`, `kernel_process_block_current` | a core takes a Ready process whose stack no core owns, and a parent with a continuation only once the child's stack is free too, and marks it Running before it is current; from the idle loop, the span raised on the idle stack and left raised by the resume (`idleRaised`, #1381) | affinity -- irrelevant to `StartsOnFreeStack`: it only forbids some reservations, and the model already allows each one it forbids; the debugger-armed starvation injection of the busy-pair control -- irrelevant to `StartsOnFreeStack`: like affinity it only forbids some reservations; the boot gate before the first start after main() hands off (#831) -- irrelevant to `StartsOnFreeStack`: like affinity it only forbids some reservations; the unlocked activation preparation before the commit -- irrelevant to `StackSafety`: it moves no stack, and the reserved process is Running, so no other core can take it; the per-CPU DDB claim -- irrelevant to `StackSafety`: it changes neither runnable eligibility nor stack ownership | `1c29b67facc5` |
| `Commit` | `kernel_process_secondary_start_reserved`, `kernel_process_exit_reserved` | the reserved successor becomes current on a core with no running current process | the ordinary resume permit check -- irrelevant to `StackSafety`: a refusal returns the reservation without changing stack ownership, and a success leaves the physical handoff to `SwitchComplete`; an exit's reserved successor that sleeps in the kernel (#1768) -- irrelevant to `StackSafety`: the exit reserves none, and meeting one stops the kernel before any stack changes hands; the number the commit takes and an ASID rollover inside it (#1738) -- modelled elsewhere: `AsidRollover.Commit`; Ready wait4 marker consumption -- irrelevant to `StackSafety`: it changes no physical owner, and the reservation already checked the child stack before clearing the marker | `c2f58a9ddc4b` |
| `SwitchAway` | `kernel_process_schedule_reserved`, `process_selected_frame_headroom`, `process_resume_admit_scheduled`, `kernel_process_block_reserved` | the reserved successor replaces a running current process, which is preempted, naps (including a voluntary ext2 or TCP mutex wait), or blocks in wait4; the core still stands on the outgoing stack, or on its IRQ stack inside an interrupt from EL0 | which child a wait4 waits for, and whether it has exited -- modelled elsewhere: `Wait4Block.Wait4Block`; selected EL0 stack headroom -- irrelevant to `StackSafety`: refusal cancels the unadopted reservation before any physical ownership or current process changes; the number the commit takes and an ASID rollover inside it (#1738) -- modelled elsewhere: `AsidRollover.Commit` | `d2c5edaf5871` |
| `CloneReschedule` | `kernel_syscall_clone_child_return`, `kernel_syscall_resume_return`, `kernel_process_syscall_return_target`, `kernel_process_syscall_return_schedule`, `process_selected_frame_headroom`, `process_resume_admit_scheduled`, `kernel_process_schedule_reserved` | a deferred request can save the installed child frame and make the unstarted child Ready before the physical clone handoff; the reserved successor replaces it while this core still owns the Ready parent's stack | why the request is pending -- irrelevant to `StackSafety`: it changes no physical ownership, and the successor was reserved before replacement | `a11fcd82714c` |
| `Wait4Block` | `syscall_wait_child`, `kernel_process_block_to_idle` | a parent blocks before its child exits, with no successor | the #550 window -- modelled elsewhere: `Wait4Block.Wait4Decide`; ext2 reader admission -- irrelevant to `NoLostWakeup`: a separate wait reason serves the ext2 paths | `0c832e26a5ec` |
| `Nap` | `kernel_process_block_to_idle` | a process blocks for anything but a child's exit, with no successor | what it waits for -- irrelevant to `StackSafety`: every other wait reason blocks and wakes the same way | `b1d46bbab9a4` |
| `Wake` | `kernel_process_tick_wake_scan`, `kernel_process_tick_wake_one`, `kernel_process_uart_wake`, `kernel_process_uart_tx_wake_all`, `kernel_process_signal_wake`, `kernel_process_pipe_wake`, `kernel_process_poll_wake`, `kernel_process_poll_wake_locked`, `kernel_process_terminal_poll_wake`, `kernel_process_futex_wake`, `kernel_process_keyed_wake_one`, `kernel_process_ext2_wake`, `kernel_process_ext2_keyed_wake`, `kernel_process_terminal_settings_wake`, `kernel_process_wait4_wake_threads` | a napping process becomes Ready wherever its stack is | which wait ends (a deadline, the terminal, a pipe, a poll, a futex, ext2, the terminal settings, a signal) -- irrelevant to `StackSafety`: each makes a Blocked process Ready and moves no stack; a signal or a sibling thread's call that ends a wait4 before the child exits -- irrelevant to `StackSafety`: the model's `Nap` then `Wake` gives the same states, since `Blocked` differs from `Napping` only in what `ChildExit` does to it and the wake comes first | `cd17cc8d774d` |
| `ChildExit` | `kernel_process_child_exit`, `kernel_syscall_exit_current_process`, `kernel_syscall_exit_child_after_fds`, `signal_return_exit` | the child becomes a zombie and wakes a Blocked parent, leaving it Ready with its continuation; the core still stands on the zombie's stack. The exit runs from a syscall or, since #949, from the return-to-EL0 hook after `SwitchComplete` has settled the core on the process's stack: the same `Settled` state the action requires. A framed syscall exit completes descriptor teardown before publishing the zombie | TCP lock wait that switches directly to a successor -- modelled elsewhere: `StackOwnership.SwitchAway`; TCP lock wait with no successor, including the selected EL0 signal return's reserved TaskMutex park through the idle departure (#1481) -- modelled elsewhere: `StackOwnership.Nap`; zombie draining -- guarded: `scheduled_process_exited_take` fail-stops with `reap-on-owned-stack`; SIGCHLD -- irrelevant to `StackSafety`: it moves no stack and no core's current process; CPU-time accounting (#1309) -- irrelevant to `StackSafety`: it adds to counters under the run lock and moves no stack; the init-child exit log line (#887) -- irrelevant to `StackSafety`: it only reads the record under the run lock and writes the log | `0a91e6713e82` |
| `ChildExitStart` | `kernel_process_child_exit` | the same exit reserving the woken parent for this core at once, only when no core owns the parent's stack; `Commit` makes it current | affinity -- irrelevant to `StartsOnFreeStack`: it only forbids some starts, and the model already allows each one it forbids; a process asleep in the kernel is not taken as the successor (#1768) -- irrelevant to `StartsOnFreeStack`: the direct start is of a parent in wait4, which waits at EL0; CPU-time accounting (#1309) -- irrelevant to `StartsOnFreeStack`: it adds to counters under the run lock and starts nothing | `7de176229276` |
| `ChildExitHandoff` | `kernel_process_child_exit` | the same exit taking, in the same hold, another Ready process whose stack no core owns (a parent not in wait4, or `kernel_process_next_ready`'s successor) and reserving it for this core; a parent the exit wakes is not taken there (#1831); `Commit` makes it current | affinity -- irrelevant to `StartsOnFreeStack`: it only forbids some takes, and the model already allows each one it forbids; a successor asleep in the kernel, whatever its wait reason (#1768) -- irrelevant to `StartsOnFreeStack`: it is released Ready instead and the core idles, which `ChildExit` covers; CPU-time accounting (#1309) -- irrelevant to `StartsOnFreeStack`: it adds to counters under the run lock and starts nothing | `7de176229276` |
| `IdleEnter` | `kernel_process_stack_idle_complete`, `kernel_process_stack_idle_blocked`, `kernel_idle_exit_reenter`, `kernel_idle_block_reenter` | a core with no current process moves to its idle stack and releases the one it stood on; the reenter resets the idle stack's preempt word (#1381) | the orphan check in the same hold (#1310) -- modelled elsewhere: `OrphanReap.ChildLeave`; the parked `kernel_activity` word (#1322) -- irrelevant to `StackSafety`: a diagnostic byte in the record under the run lock, it moves no stack | `e4b07db9cc0e` |
| `Wait4Reap` | `kernel_syscall_wait4_deliver`, `kernel_process_reap_claim` | the parent reaps once the child's stack is free | which process reaps (a deferred reap, an exiting parent's drain) -- guarded: `scheduled_process_exited_take` fail-stops with `reap-on-owned-stack` | `d369c423f204` |
| `LeaveBegin` | `kernel_process_core0_leave_excluded`, `kernel_process_migrate_current` | a running process stops being its core's current process and stays Running | why it leaves (affinity or the tick) -- irrelevant to `StackSafety`: the model lets a running process leave at any step, which covers every reason; syscall affinity re-admission -- irrelevant to `StackSafety`: it leaves both the current process and physical stack owner unchanged, and a committed departure still leaves the outgoing stack held through `LeaveComplete` | `e0c29fa207e8` |
| `LeaveComplete` | `kernel_process_stack_idle_yield`, `kernel_idle_yield_reenter` | on the idle stack, the process the core stood on is made Ready and its stack released; the reenter resets the idle stack's preempt word (#1381) | the parked `kernel_activity` word (#1322) -- irrelevant to `StackSafety`: a diagnostic byte in the record under the run lock, it moves no stack | `6e6d3b22f6a3` |
| `InterruptDepart` | `kernel_process_stack_interrupt_depart` | an interrupt from EL0 moves the core to its IRQ stack and releases the interrupted process's stack; the process stays current and Running, and `SwitchComplete` takes it back at the return; the generated entry zeroes the IRQ stack's preempt word (#1382, `IRQ_ENTRY_RESETS`) | which interrupt it was -- irrelevant to `StackSafety`: every lower-EL IRQ enters through the same hook; the parked `kernel_activity` word (#1322) -- irrelevant to `StackSafety`: a diagnostic byte in the record under the run lock, it moves no stack | `ef92e05df691` |
| `TickLeave` | `kernel_process_tick_leave_excluded`, `kernel_idle_tick_reenter` | inside that interrupt, a process that may no longer run here is made Ready, its stack already free, and the core idles; the reenter resets the idle stack's preempt word (#1381, `TICK_IDLE_RESETS`) | why it may not run here (its mask), including the spread test hook, and the hook's observation after Ready publication -- irrelevant to `StackSafety`: the model lets it leave at any interrupt, and the observation changes neither stack ownership nor process state | `26361ae87482` |
| `PreemptEL1` | `kernel_tick`, `kernel_process_stack_switch_complete` | a tick taken at EL1 inside a syscall leaves the process Ready while this core still owns and stands on its stack, which still holds live kernel frames; the release is `SwitchComplete`'s, at the return into the successor, and the core that takes the process takes the stack (GitHub issue #992) | that an EL1 switch is produced only inside the stage 8 window or the stage 9 (c) real window around /bin/protocol-trace's ext2 reads (`kernel/kernel/el1_preempt_scenario.tkb`) -- irrelevant to `StackSafety`: outside it `kernel_tick`'s El1 branch requests a reschedule, taken at the syscall return as `SwitchAway`, so the kernel's behaviours are a subset of the model's, and /bin/protocol-trace's window replays the real ones; the tick's CPU-time charge (#1309) -- irrelevant to `StackSafety`: it adds to a counter under the run lock, on both levels, and changes no state, owner or current process; the tick's note of the wall clock (#2165) -- irrelevant to `StackSafety`: one atomic word raised to the current second, which no switch reads; the El1 frame's registers -- irrelevant to `StackSafety`: the frame type (`FrameRef[process, ExceptionLevel::El1]`) keeps deliveries out of it, and no register moves a stack; the preempt count the switch leaves on the preempted stack (#638 slices 2 and 3: a per-stack word, zero at a switch and checked zero at the resume) -- irrelevant to `StackSafety`: a word on that stack's own run, it moves no stack; the consult's refusal of a tick that interrupted a masked priority mask, and the El1 resume's stop on a masked shadow (#638 stage 9) -- irrelevant to `StackSafety`: a refusal only removes switches, and the stop moves no stack; the real window's cross-CPU phase (#638 stage 9), whose switch marks a per-CPU flag and whose resume on another CPU counts -- irrelevant to `StackSafety`: the model's PreemptEL1 already lets any core take the process and its stack, and the flag and counter move no stack | `827cdeb56a55` |

The kernel state behind the model, checked against the compiled kernels
(`docs/MODEL_STATE_CHECK.md`, #2141):

| Variable | Kernel state | Changed in |
| --- | --- | --- |
| `state` | `ProcessStateCell.value` | hold of `ProcessRunGuard` |
| `reapPending` | `ProcessStateCell.value` | hold of `ProcessRunGuard` |
| `current` | `ExecutionState.current_handle`, `ExecutionState.current_live` | hold of `ProcessRunGuard` |
| `stands` | `ExecutionState.stack_handle`, `ExecutionState.stack_live` | hold of `ProcessRunGuard` |
| `owner` | `ProcessSchedulePart.stack_owner_word` | hold of `ProcessRunGuard` |
| `reserved` | none: a linear reservation token in the reserving function's locals | - |
| `interrupted` | none: the CPU's exception level | - |
| `idleRaised` | none: the preempt word on the idle stack, written by the compiler's preempt-count sequences | - |
| `irqRaised` | none: the preempt word on the IRQ stack, written by the generated exception entry | - |

These functions write that state for their caller, so their callers are the
writers the tables must name:

| Accessor | Why its callers are the writers |
| --- | --- |
| `execution_current_set_handle` | the one store of the current handle; the caller decides which process is current |
| `execution_current_set_live` | the one store of the current live bit; the caller decides whether the core has a current process |
| `execution_stack_set_handle` | the one store of the physical stack's handle; the caller has moved, or is about to move, the stack |
| `execution_stack_set_live` | the one store of the physical stack's live bit; the caller decides |
| `process_schedule_set_stack_owner_of` | the stack owner word by handle; the caller decides the core |
| `scheduled_process_block` | a transition on a `Running` token; the caller decides to block |
| `scheduled_process_yield` | a transition on a `Running` token; the caller decides to give the process up |
| `scheduled_process_wake` | a transition on a `Blocked` token; the caller decides what woke it |
| `scheduled_process_wake_keeping_wait4` | a transition on a `Blocked` token, keeping the wait4 continuation |
| `scheduled_process_exit` | a transition on a `Running` token; the caller decides to exit |
| `scheduled_process_exited_take` | takes an `Exited` record for one reaper; the caller decides to reap |
| `scheduled_process_cancel_clone` | a transition on a `Constructing` token; the caller decides the clone failed |
| `scheduled_process_finish_clone` | a transition on a `Constructing` token; the caller installs the child's frame |
| `scheduled_process_publish` | the new record becomes `Constructing`; the caller is creating it |
| `scheduled_process_start_publish` | a transition on a `Ready` token; the caller decides to start it |
| `scheduled_process_record_reset` | writes a record free before its removal; the caller decides to remove |
| `scheduled_process_slot_remove` | zeroes and frees a record; the caller decides to remove |
| `process_pool_alloc_held` | zeroes a new slot that nothing names yet; the caller is creating a record |
| `kernel_process_yield_handle` | yields the process a handle names; the caller decides which one |
| `scheduled_process_start_on` | a transition on a `Ready` token; the caller decides to start it |
| `scheduled_process_start_observed` | the same start with its queue removal and note; the caller decides to start it |
| `scheduled_process_probe_start` | the same start for a probe's own process; the probe decides |
| `execution_current_set_live_here` | takes the run lock around the one store; the caller decides |

These write that state and perform no action of the model:

| Writes with no action | Variables | Why it needs none | Reviewed |
| --- | --- | --- | --- |
| `kernel_process_clone_begin` | `state` | irrelevant to `StackSafety`: it creates the child's record as Constructing, the state `Init` already gives the child | `e2181b5223d1` |
| `kernel_process_clone_rollback` | `current`, `state` | irrelevant to `StackSafety`: a clone that fails gives the parent back as current on its own stack and removes the child, which is the state before `CloneBegin` | `dbc7eb32afbc` |
| `kernel_process_secondary_start_reserved` | `state` | irrelevant to `StackSafety`: a reservation given back returns the record to Ready with no stack or current process changed, which is the state before `Reserve` | `505bab0ea50f` |
| `kernel_process_exit_reserved` | `state`, `reapPending` | irrelevant to `StackSafety`: a refused reservation gives the successor back Ready, holding no stack and nobody's reserved successor, and the successor's wait4 marker is consumed only after the reservation checked the child's stack | `2b64b81965bb` |
| `kernel_process_schedule_cancel_reserved` | `state` | irrelevant to `StackSafety`: a reservation given back returns the record to Ready with no stack or current process changed, which is the state before `Reserve` | `a36b5532a0db` |
| `kernel_process_ext2_drain_land` | `state` | irrelevant to `StackSafety`: a resuming record becomes plainly Running, the same model state | `76f020f156ec` |
| `scheduled_process_alloc_pending` | `state` | irrelevant to `StackSafety`: it creates, rolls back or removes a record that no core runs and no stack owner names, outside the processes `Init` starts with | `a8f87f91a9e8` |
| `scheduled_process_alloc_unpublished` | `state`, `owner` | irrelevant to `StackSafety`: it creates, rolls back or removes a record that no core runs and no stack owner names, outside the processes `Init` starts with | `ed34200f216c` |
| `scheduled_process_alloc_finish` | `state`, `owner` | irrelevant to `StackSafety`: it creates, rolls back or removes a record that no core runs and no stack owner names, outside the processes `Init` starts with | `7069211abf09` |
| `scheduled_process_alloc_abandon` | `state`, `owner` | irrelevant to `StackSafety`: it creates, rolls back or removes a record that no core runs and no stack owner names, outside the processes `Init` starts with | `7811c3c2340c` |
| `scheduled_process_reap_remove_record` | `state`, `owner` | irrelevant to `StackSafety`: it removes a record already taken for its reap (`Wait4Reap`), which no model action reads | `a8e2011723f4` |
| `scheduled_process_retired_stack_take` | `state`, `owner` | irrelevant to `StackSafety`: it zeroes the record that only held a listed stack (#2738), which stands for no process of the model | `a866319df330` |
| `scheduled_process_alloc_boot_thread` | `state`, `owner` | irrelevant to `StackSafety`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `fcb02cd5820c` |
| `kernel_process_init_publish` | `state`, `owner` | irrelevant to `StackSafety`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `02268bc9df4d` |
| `kernel_process_boot_handoff` | `state`, `current`, `stands`, `owner` | irrelevant to `StackSafety`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `1e984858b048` |
| `kernel_process_execution_reset` | `current`, `stands` | irrelevant to `StackSafety`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `cebf5ff911a3` |
| `kernel_process_start_handle` | `state`, `stands`, `owner` | irrelevant to `StackSafety`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `a2438dd16ffe` |
| `scheduled_process_release_every_process` | `state`, `owner` | irrelevant to `StackSafety`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `86bf1760af24` |
| `fd_refcount_contention_probe` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `32b14497ba4b` |
| `kernel_process_clone_unselectable_probe` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `0c057cede87c` |
| `kernel_process_execution_observation_probe_held` | `current`, `stands` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `0bbd5f9803eb` |
| `kernel_process_exit_continuation_probe` | `state`, `current` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `4d74ec5b6e84` |
| `kernel_process_exit_waiter_probe` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `d8636d82382f` |
| `kernel_process_fanout_probe` | `current` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `116628f12c5f` |
| `kernel_process_probe_run_to_exit_locked` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `c72f40f7ab51` |
| `kernel_process_ready_order_probe` | `state`, `owner` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `d6033669baf4` |
| `kernel_process_scheduler_probe_stack_arrive` | `stands`, `owner` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `4f526cdd1251` |
| `kernel_process_scheduler_probe_stack_depart` | `stands`, `owner` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `5aa6b443f8b1` |
| `kernel_process_stack_owner_probe` | `owner` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `a6a60312bdf2` |
| `kernel_process_scheduler_probe` | `current` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `b01695f52783` |
| `scheduled_process_probe_root_acquire` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `8efd02b475d5` |
| `scheduled_process_probe_cycle` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `8bad760002d7` |
| `scheduled_process_probe_cycle_locked` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `07148f93d2df` |
| `scheduled_process_probe_publish_ready` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `5e51310f3cef` |
| `scheduled_process_probe_root_release` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `eb2320593c56` |
| `scheduled_process_probe_second_reaper` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `cd217f16e1dc` |
| `scheduled_process_probe_slot_release` | `state`, `owner` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `6f67d30988d5` |
| `scheduled_process_probe_start_and_yield` | `state` | irrelevant to `StackSafety`: a boot probe or contention fixture on records it made itself, which stand for no model process | `2e5f89773c44` |

`CloneParentExclusive` covers the interval from `CloneBegin` to
`CloneFinish`: the constructing child's parent stack is owned by the
cloning core, and the parent is neither current nor reserved elsewhere.
This is the scheduler premise of the parent-root lookup. The model
contains no page-table entries or mapping loans.

Properties:

- `StackSafety` (#601's safety property, TLC): a core stands only on a stack
  it owns, and since `owner` names one core per stack, no stack is used by
  two cores at once.
- `RunningMatchesCores`: a Running process is held by some core -- current,
  reserved, or stood on while it leaves or finishes a clone -- and no
  process is current or reserved on two cores. The lost child violates it.
- `StartsOnFreeStack`: a core's current process, and its reserved
  successor, have a stack no other core owns. The direct start of #609
  violates it. Apalache's shallow check is given `CoreInvariants`, this and
  `RunningMatchesCores` together.
  In the kernel it is a type before it is a check: `scheduled_process_start`
  takes a `Startable` token and `scheduled_process_reap_remove` a `Reapable` one,
  made only by `scheduled_process_ready_take`, `scheduled_process_start_check`,
  `scheduled_process_restart_check` and `scheduled_process_exited_take`, each
  after reading the stack owner under the run lock. A path that starts or
  reaps without asking does not compile, and
  `scripts/check_stack_proof_states.py` fails if that set is widened. That
  the read is right stays trusted: the run-time checks in start and
  exited_take, and the trace check below, watch it.
- `IdleWaitsUnraised` (#1381, TLC): a core in its idle loop with nothing
  reserved -- the wfi, whose blockable check asks the idle stack's preempt
  word to be zero -- finds no span raised there. In the kernel the run-time
  assert at the wfi watches it, and `scripts/check_kernel_stack_top_reserve.py`
  refuses an idle entry that does not reset before the loop.
- `IrqEntersUnraised` (#1382, TLC): inside an interrupt, before the tick
  reserves a successor, the IRQ stack's preempt word holds no span. In the
  compiler the reset is part of the dispatch-stack sequence (an Alcotest case
  checks it is on the outer path only), and
  `scripts/check_kernel_stack_top_reserve.py` refuses an IRQ entry without
  `dispatch_stack: irq_stack_top` or a sequence without the reset.
- `ChildReaped` (liveness, TLC only): the parent's wait4 completes.
- Deadlock freedom: TLC's own check, which the exit variant fails.

### Checked against real runs: StackOwnershipTrace.tla

`/bin/protocol-trace` opens a window in which the kernel diffs this
model's state -- each process's state and stack owner, each core's current
process and the stack it stands on -- at every release of the run lock
(`kernel/kernel/protocol_trace.tkb`), and prints the changes when the window
closes. On every QEMU and RPi5 kernel lane,
`scripts/validate_protocol_trace.py` parses the window into a TLA+ module,
one record per hold, and TLC checks `StackOwnershipTrace.tla` against it:
is there a behaviour of this spec, with this run's cores, processes and
parent links substituted for the constants, that produces exactly that
sequence of holds? Since #606's stage 2 no enabling condition, effect or
invariant is written outside the `.tla`, so the check cannot drift from the
model, as stage 1's Python replay could.

- Observed: `state`, `owner`, `current`, `stands`. Each locked hold that
  changes them is one action of `Next`; a hold that changes nothing
  observed is a stutter; an unlocked hold may change nothing at all.
- Not observed, and chosen by TLC among the values the model allows:
  `reserved`, `interrupted`, `reapPending`. A refusal prints the state some
  behaviour reached before the refused hold, these included.
- Invariants after every hold: `StackSafety`, `RunningMatchesCores`,
  `StartsOnFreeStack`, `NoLostWakeup`, and `WaitMatchesState` (#653: a
  Running process holds no published wait except the wait4 continuation of
  a reserved process), which is the trace spec's own, not the model's.
- Not checked by TLC, because it is about the report rather than the
  protocol: a lost change, a cut report, a malformed line, a missing
  window. And one policy, also the script's: an action the probe is written
  to exercise that the matched behaviour never took fails the lane, so a
  PASS cannot be vacuous about it.
- Conventions of the parse, each stated in the script: a pid first seen
  mid-window as a fresh Constructing record (allocation is ordered by the
  pool lock, not the run lock) is Constructing from the start, as the
  model's child is; any other pid not in the opening snapshot is `Absent`,
  a state no action takes; a removed record is `Reaped`. `ParentOf` is a
  constant, so a window in which a parent link changes (a reparented
  orphan) is refused before TLC runs; the link the kernel clears while it
  removes a record is the same link.

What a PASS claims is narrow: every transition the kernel made in that
window is one the model has. It says nothing about paths the window did not
run, and nothing about whether the model is right. What it catches is a
path the model lacks that runs routinely: #609's direct start ran on every
ordinary wait4 wake, and the recorded window checked without
`ChildExitStart` fails on the first one. A rare path stays unmodelled
until a run takes it: the exit's same-hold take of a parent that was
Ready, not in wait4, first ran under a loaded land (#1831), and that
window (`kernel/tests/qemu/protocol_trace_exit_handoff.window`) checked
without `ChildExitHandoff` fails at its hold. The controls
(`scripts/protocol_trace_tlc_controls.py`, part of `make modelcheck`) also
plant #609's start on an owned stack and 765a27af's leave on the parent's
stack: the fixed model refuses each at its hold, and the model with the
variant's guard dropped takes it and breaks `StartsOnFreeStack` or
`RunningMatchesCores` -- the refusal is the guard's.

Wait4Block.tla is checked through the same run, not instantiated: its
`RECHECK` is an enabling condition of this model's `Wait4Block` and
`SwitchAway` (`WaitsForChild`: no child of the blocking parent has exited),
"an exit wakes exactly its parent" is how `ChildExit` uses `ParentOf`, and
its `NoLostWakeup` is an invariant of this model over every parent. Its own
coarser actions (`Wait4Decide`, `Dispatch`, `Preempt`) have no hold of
their own to match. The controls plant #550's two shapes, a block with a
zombie child and an exit that wakes nobody, and a wake of the wrong
process. Narrower than this model's tie: the "decided" window between
wait4's two critical sections is not a state the trace can see, so what is
checked is that the publication closing it re-checks, not that the window
is closed. Blocking needs the child's nap to have started before the parent
reaches wait4, which a stalled vCPU can spoil, so a window may never block
a parent and then says nothing about this model. One awaited child at a
time is assumed, as `/bin/protocol-trace` runs: a parent that waits for one
pid while another child is already a zombie would be refused although the
kernel is right.

## TickWake.tla -- per-CPU deadline and NetRx wake lists (#829)

Two cores, two processes. A process blocked on a deadline or a NetRx retry
is queued on the list of the core it blocked on, and that core's tick wakes
it. `PERCPU = FALSE` is the kernel before #829, where core 0's tick was the
only walker: with core 0 masked for good, TLC finds a sleeper on core 1
never woken (`core0only` loses `PeerSleeperWakes`). `UNLINK = FALSE` is a
signal wake that leaves the record on its list (`nounlink` breaks
`ListsMatchBlocked`).

Since #2154 a core's list in the model is a set of queues in the kernel: the
64 buckets of that core's timer wheel and the queue of the waits every tick
ends. A record is on at most one of them, so the model's set is their union.
That a tick looks in every bucket that can hold a due entry is arithmetic, not
interleaving: `linux_user/tick_wheel` compares it with a plain search.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Block` | `scheduled_process_block`, `kernel_process_tick_wake_enqueue`, `process_wheel_insert`, `process_queue_append` | Blocked is published and the record queued on this core's list in one critical section | the successor choice and the switch -- modelled elsewhere: `Wait4Block.Wait4Block`; waits a tick does not end -- irrelevant to `ListsMatchBlocked`: they are never queued, and the model's processes stand for the queued ones; the ready queues and ITIMER_REAL lists that `process_queue_append` also serves -- irrelevant to `ListsMatchBlocked`: they are not tick wake lists | `6bc4c5b8990f` |
| `Expire` | `kernel_process_tick_wake_due_of` | a queued wait becomes due (a NetRx retry, or a deadline rerun on every tick for ppoll's socket wait (#1951), is due at once) | the deadline's value -- irrelevant to `PeerSleeperWakes`: only whether it has passed decides a wake | `665d62cd5f8a` |
| `Tick` | `timer_irq_handler`, `kernel_process_tick_wake_if_due`, `kernel_process_tick_wake_scan`, `kernel_process_tick_wake_one` | a core's tick, core 0's included through the same entry since #932, wakes every due record on its own list, and no other list | the unlocked due-word skip -- irrelevant to `PeerSleeperWakes`: the word is never above the earliest due entry, so a skipped tick had nothing due; the buckets a tick passes over -- irrelevant to `PeerSleeperWakes`: they hold no due entry (`linux_user/tick_wheel`, #2154); the frame result write, the per-core tick times and the watched pid's wake record (#863) -- irrelevant to `ListsMatchBlocked`: they change no state or list | `47a24ec1a282` |
| `SignalWake` | `scheduled_process_wake_ready`, `process_ready_enqueue`, `process_queue_remove`, `kernel_process_signal_deliver_to`, `kernel_process_signal_wake`, `kernel_process_futex_wake`, `kernel_process_poll_wake`, `kernel_process_poll_wake_locked`, `kernel_process_terminal_poll_wake` | a wake that is not the tick makes the record Ready and, with `UNLINK`, takes it off its list | which signal and its pending bits -- irrelevant to `ListsMatchBlocked`: only the state and list change matters; what else ends a wait, a futex wake or a ready descriptor -- irrelevant to `ListsMatchBlocked`: it changes the state and the list as a signal does | `d00a0b0e16f3` |
| `Run` | `kernel_process_schedule`, `kernel_process_secondary_start`, `kernel_process_block_current` | a Ready process runs again on the core its mask allows | stack ownership -- modelled elsewhere: `StackOwnership.Reserve`; the commit of the reservation, a later critical section -- irrelevant to `ListsMatchBlocked`: the record is off every list from the reservation on | `1c29b67facc5` |
| `SetAffinity` | `kernel_process_affinity_set`, `scheduled_process_set_affinity_mask` | the mask changes, and a queued sleeper stays on its list | the pin and the migration of a running process -- irrelevant to `PeerSleeperWakes`: neither touches a list; the caller's right to place the process and the empty mask (#2151) -- irrelevant to `PeerSleeperWakes`: a refusal changes no mask | `ca3e7201674d` |
| `Mask` | `workload_peer_sleep_progress` | core 0 masks its interrupts and takes no tick | how long -- irrelevant to `PeerSleeperWakes`: the model masks for good, the worst case; the wake record it reads (#863) -- irrelevant to `PeerSleeperWakes`: watching changes no state or list | `c19a9595d7f5` |

The kernel state behind the model, checked against the compiled kernels
(`docs/MODEL_STATE_CHECK.md`, #2141):

| Variable | Kernel state | Changed in |
| --- | --- | --- |
| `state` | `ProcessStateCell.value` | hold of `ProcessRunGuard` |
| `home` | `ProcessSchedulePart.affinity_mask` | hold of `ProcessRunGuard` |
| `blockedOn` | none: ghost, for `PeerSleeperWakes` | - |
| `due` | `ProcessWaitDecision.deadline_ticks` | hold of `ProcessRunGuard` |
| `list` | `ProcessSchedulePart.queue_links`, `ProcessQueues.heads` | hold of `ProcessRunGuard` |
| `masked` | none: core 0's interrupt mask, a CPU register | - |

| Accessor | Why its callers are the writers |
| --- | --- |
| `scheduled_process_yield` | a transition on a `Running` token; the caller decides to give the process up |
| `scheduled_process_wake` | a transition on a `Blocked` token; the caller decides what woke it |
| `scheduled_process_wake_keeping_wait4` | a transition on a `Blocked` token, keeping the wait4 continuation |
| `scheduled_process_exit` | a transition on a `Running` token; the caller decides to exit |
| `scheduled_process_exited_take` | takes an `Exited` record for one reaper; the caller decides to reap |
| `scheduled_process_cancel_clone` | a transition on a `Constructing` token; the caller decides the clone failed |
| `scheduled_process_finish_clone` | a transition on a `Constructing` token; the caller installs the child's frame |
| `scheduled_process_publish` | the new record becomes `Constructing`; the caller is creating it |
| `scheduled_process_start_publish` | a transition on a `Ready` token; the caller decides to start it |
| `scheduled_process_start_on` | a transition on a `Ready` token; the caller decides to start it |
| `scheduled_process_start_observed` | the same start with its queue removal and note; the caller decides to start it |
| `scheduled_process_probe_start` | the same start for a probe's own process; the probe decides |
| `kernel_process_yield_handle` | yields the process a handle names; the caller decides which one |
| `scheduled_process_record_reset` | writes a record free before its removal; the caller decides to remove |
| `scheduled_process_slot_remove` | zeroes and frees a record; the caller decides to remove |
| `process_pool_alloc_held` | zeroes a new slot that nothing names yet; the caller is creating a record |

| Writes with no action | Variables | Why it needs none | Reviewed |
| --- | --- | --- | --- |
| `fd_refcount_contention_probe` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `32b14497ba4b` |
| `kernel_process_clone_unselectable_probe` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `0c057cede87c` |
| `kernel_process_exit_continuation_probe` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `4d74ec5b6e84` |
| `kernel_process_exit_waiter_probe` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `d8636d82382f` |
| `kernel_process_probe_run_to_exit_locked` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `c72f40f7ab51` |
| `kernel_process_ready_order_probe` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `d6033669baf4` |
| `scheduled_process_probe_cycle` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `8bad760002d7` |
| `scheduled_process_probe_cycle_locked` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `07148f93d2df` |
| `scheduled_process_probe_root_acquire` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `8efd02b475d5` |
| `scheduled_process_probe_root_release` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `eb2320593c56` |
| `scheduled_process_probe_second_reaper` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `cd217f16e1dc` |
| `scheduled_process_probe_start_and_yield` | `state` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `2e5f89773c44` |
| `scheduled_process_probe_slot_release` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `6f67d30988d5` |
| `scheduled_process_probe_publish_ready` | `state`, `home` | irrelevant to `ListsMatchBlocked`: a boot probe or contention fixture on records it made itself, which stand for no model process | `5e51310f3cef` |
| `kernel_process_pin_current_locked` | `home` | irrelevant to `PeerSleeperWakes`: it pins the running process, which is on no list | `0cc76129410c` |
| `scheduled_process_copy_affinity_mask` | `home` | irrelevant to `PeerSleeperWakes`: it gives a new record its parent's mask, outside the processes `Init` starts with | `5bb326b43e2c` |
| `scheduled_process_reset_syscall_state_everywhere` | `home` | irrelevant to `PeerSleeperWakes`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `4fabe833c8a6` |
| `kernel_process_boot_handoff` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `1e984858b048` |
| `kernel_process_init_publish` | `state` | irrelevant to `ListsMatchBlocked`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `02268bc9df4d` |
| `kernel_process_start_handle` | `state` | irrelevant to `ListsMatchBlocked`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `a2438dd16ffe` |
| `scheduled_process_alloc_boot_thread` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `fcb02cd5820c` |
| `scheduled_process_release_every_process` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `86bf1760af24` |
| `scheduled_process_alloc_pending` | `state` | irrelevant to `ListsMatchBlocked`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `a8f87f91a9e8` |
| `kernel_process_clone_begin` | `state` | irrelevant to `ListsMatchBlocked`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `e2181b5223d1` |
| `kernel_process_clone_context_install` | `state` | irrelevant to `ListsMatchBlocked`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `1c2a99c583bb` |
| `kernel_process_clone_rollback` | `state` | irrelevant to `ListsMatchBlocked`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `dbc7eb32afbc` |
| `scheduled_process_alloc_abandon` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `7811c3c2340c` |
| `scheduled_process_alloc_finish` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `7069211abf09` |
| `scheduled_process_alloc_unpublished` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `ed34200f216c` |
| `scheduled_process_reap_remove_record` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `a8e2011723f4` |
| `scheduled_process_retired_stack_take` | `state`, `home`, `list`, `due` | irrelevant to `ListsMatchBlocked`: it zeroes the record that only held a listed stack (#2738), which stands for no process of the model | `a866319df330` |
| `kernel_process_reap_claim` | `state` | irrelevant to `ListsMatchBlocked`: it takes an exited record, which is on no list | `83ca88b9fc64` |
| `kernel_process_child_exit` | `state` | irrelevant to `ListsMatchBlocked`: the exiting process and a parent Blocked in wait4 are on no list | `7de176229276` |
| `kernel_process_schedule_reserved` | `state` | irrelevant to `ListsMatchBlocked`: it moves a process between Running and Ready, neither of which is on a list | `78842ee28776` |
| `kernel_process_schedule_cancel_reserved` | `state` | irrelevant to `ListsMatchBlocked`: it moves a process between Running and Ready, neither of which is on a list | `a36b5532a0db` |
| `kernel_process_secondary_start_reserved` | `state` | irrelevant to `ListsMatchBlocked`: it moves a process between Running and Ready, neither of which is on a list | `505bab0ea50f` |
| `kernel_process_exit_reserved` | `state` | irrelevant to `ListsMatchBlocked`: it moves a process between Running and Ready, neither of which is on a list | `2b64b81965bb` |
| `kernel_process_tick_leave_excluded` | `state` | irrelevant to `ListsMatchBlocked`: it moves a process between Running and Ready, neither of which is on a list | `7b2a3a2377bb` |
| `kernel_process_stack_idle_yield` | `state` | irrelevant to `ListsMatchBlocked`: it moves a process between Running and Ready, neither of which is on a list | `50f25d3f4acc` |
| `kernel_process_block_reserved` | `state` | irrelevant to `ListsMatchBlocked`: it moves a process between Running and Ready, neither of which is on a list | `84ecdc636654` |
| `kernel_process_ext2_drain_land` | `state` | irrelevant to `ListsMatchBlocked`: a resuming record becomes plainly Running, the same model state | `76f020f156ec` |
| `kernel_process_ext2_keyed_wake` | `state` | irrelevant to `ListsMatchBlocked`: it wakes waits no tick ends, whose records are on no list, and the model's processes stand for the queued ones | `c26ea407517c` |
| `kernel_process_ext2_wake` | `state` | irrelevant to `ListsMatchBlocked`: it wakes waits no tick ends, whose records are on no list, and the model's processes stand for the queued ones | `5d1040d008e0` |
| `kernel_process_keyed_wake_one` | `state` | irrelevant to `ListsMatchBlocked`: it wakes waits no tick ends, whose records are on no list, and the model's processes stand for the queued ones | `defaa247cf11` |
| `kernel_process_pipe_wake` | `state` | irrelevant to `ListsMatchBlocked`: it wakes waits no tick ends, whose records are on no list, and the model's processes stand for the queued ones | `d2d99a4d5753` |
| `kernel_process_terminal_settings_wake` | `state` | irrelevant to `ListsMatchBlocked`: what it wakes itself is a wait no tick ends, whose record is on no list, and the model's processes stand for the queued ones, as do its pollers, which `kernel_process_terminal_poll_wake` wakes, a `SignalWake` | `77bf0ba13e66` |
| `kernel_process_uart_tx_wake_all` | `state` | irrelevant to `ListsMatchBlocked`: what it wakes itself is a wait no tick ends, whose record is on no list, and the model's processes stand for the queued ones, as do its pollers, which `kernel_process_terminal_poll_wake` wakes, a `SignalWake` | `c2e2ab0ea925` |
| `kernel_process_uart_wake` | `state` | irrelevant to `ListsMatchBlocked`: it wakes waits no tick ends, whose records are on no list, and the model's processes stand for the queued ones | `2df821e0e6a0` |
| `kernel_process_wait4_wake_threads` | `state` | irrelevant to `ListsMatchBlocked`: it wakes waits no tick ends, whose records are on no list, and the model's processes stand for the queued ones | `4c6757bd6098` |
| `process_wait_decision_set_deadline` | `due` | modelled elsewhere: `Block` | `da893bd539b1` |
| `futex_queue` | `due` | modelled elsewhere: `Block` | `e0521e519c4c` |
| `futex_unqueue` | `due` | irrelevant to `PeerSleeperWakes`: the running process disarms its own deadline once its wait has ended | `0ae0d187095f` |
| `kernel_process_current_signal_interrupt` | `due` | irrelevant to `PeerSleeperWakes`: the running process disarms its own deadline once its wait has ended | `b8560465e0cf` |
| `kernel_process_tick_wake_one` | `due` | irrelevant to `PeerSleeperWakes`: it disarms the deadline of the record it wakes, which the next `Block` arms again | `5fd1b5bec150` |
| `kernel_process_signal_wake` | `due` | irrelevant to `PeerSleeperWakes`: it disarms the deadline of the record it wakes, which the next `Block` arms again | `cc2810997961` |

Properties:

- `ListsMatchBlocked`: a process is on a list exactly while it is Blocked,
  and on one list.
- `PeerSleeperWakes` (liveness, TLC only): a due sleeper that blocked on
  core 1 is woken although core 0 is masked for good, under weak fairness
  of each core's tick.

## IdleKick.tla -- an idle core and the wake that is for it (#2321)

Three cores that go round the idle loop, and up to four wakes. A core looks for a
process, masks its interrupts, looks again and waits in `wfi`; whoever makes a
process Ready sends one core that waits an interrupt. A core that runs a process
keeps the first one that it wakes and may run itself: after a write to a pipe, an
unlock or a fork it mostly waits next. Before #2321 a wake sent nothing
(`nokick`), and the core saw it at its next tick. The tick is not in the model,
since it would end every wait that a fault leaves.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `LookFinds`, `LookFindsNone` | `kernel_process_secondary_start`, `process_idle_look`, `process_idle_leave` | one hold of the run lock: the core is no waiter any more, takes a Ready process or none, and tells a core that waits when another is left | the affinity mask -- irrelevant to `NoSleepBeside`: the kernel asks it before each kick, and the model's processes stand for those that every core may run; a stack that a core has still to leave -- modelled elsewhere: `StackOwnership.Wake` | `f4749dba86c7` |
| `LastLook` | `kernel_process_idle_wait_begin` | the second look and the mark that the core waits are one hold of the run lock | the starvation report -- irrelevant to `NoSleepBeside`: it changes no state | `b1f30bd43e27` |
| `Wfi`, `WfiEnds`, `Open` | `kernel_idle_loop` | the interrupts are masked from before the last look until after the wait, and a pending one ends the wait | the passes between the looks -- irrelevant to `NoSleepBeside`: what they wake is `WakeHere` | `3658ba5ae83d` |
| `WakeElsewhere`, `WakeKept`, `WakeHere`, `Kick` | `process_ready_enqueue`, `process_wake_spreads`, `process_idle_kick` | a process becomes Ready and one waiting core is told, in one hold of the run lock; a core that has no other Ready process keeps the one that it may run, and a core in the loop looks itself | which core is told -- irrelevant to `NoSleepBeside`: the model takes any | `5a0e0c27e453` |

Properties:

- `NoSleepBeside`: no core waits with nothing pending beside more Ready processes
  than one for each running core that keeps one, unless another core is on its way
  to look. A kept process waits until its core blocks or for the next tick, 15.6 ms
  at the most, as every wake did before #2321. `nolook` waits on its first look,
  `nomask` lets the interrupt in between the look and the wait, and `nochain`
  leaves the second of two processes that woke on one idle core. `keepsall` lets
  a core keep every process that it wakes.

## PipeWait.tla -- a pipe's reader and writer on two CPUs (#1042)

One pipe of `CAP` = 4 bytes, a writer that makes writes of 1, 6 and 2 bytes
and then closes its end, and a reader that reads any part of what is there
until end of file. A write of at most `ATOMIC` = 2 bytes waits until it fits
whole; the one longer than the pipe puts what fits once that is `ATOMIC`
bytes and goes on after its wait (#1625). A look at the pipe is one critical
section under the pipe's own lock; one that must wait names the pipe in its
process record and sets the pipe's waiting flag before the lock is let go
(`pipe_put_waiting`), and Blocked is published in a later critical section
under the run lock. A change that ends a wait -- a byte into the empty pipe,
the write end's close, the room reaching `ATOMIC` -- reads and clears the flag
under the pipe lock and, when it was set, walks the records under the run
lock (`pipe_put_changed`, `kernel_process_pipe_wake`); another change leaves
the flag. That a change cannot skip its wake is the compiler's: a change
returns a linear `PipeChange`, and only `pipe_put_changed` discharges it.
A read, a write or an accept(2) that waits on a TCP connection sleeps the
same way (#1957): `tcp_connection_wait_name` names it and sets its flag under
the connection's lock, and every release (`tcp_connection_release_due`)
compares what the holder left with what was published before; a change clears
the flag under the lock, and the walk comes after it.

`NAMED_UNDER_LOCK = FALSE` names the pipe after the lock is let go: a change
between the look and the name finds the flag clear, and the waiter sleeps
beside a byte (`unlocked` breaks `NoLostWakeup`). `RECHECK = FALSE` is a
Blocked publication that does not ask whether a wake already took the name:
a change between the name and the block clears it while the waiter is still
Running (`norecheck` breaks `NoLostWakeup`). `FLAG_KEPT = FALSE` lets a change
that wakes nobody clear the flag, as a `writev` of nothing did (#2270): the
next one that should wake finds it clear (`flaglost` breaks `NoLostWakeup`).

`POLL = TRUE` (#638 R2, maintainer D31) makes the reader a ppoll-then-read
loop whose scan reads the pipe without its lock, from the word each holder
publishes before it lets go (`pipe_poll_publish`); between critical sections
that word is the state, so the scan reads the state. Ready goes to the read;
not ready goes to the locked look (`syscall_pipe_poll_wait`), whose wait
branch is `ReaderLook`'s. `poll` keeps `NoLostWakeup` and `AllRead`;
`POLL_RECHECK = FALSE`, a scan trusted to name the pipe outside the lock,
breaks `NoLostWakeup` (`pollnorecheck`).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `ReaderLook` | `syscall_pipe_io`, `syscall_pipe_transfer`, `pipe_take`, `pipe_take_parked`, `pipe_consume`, `pipe_writable`, `pipe_put_waiting`, `pipe_put_changed`, `kernel_process_pipe_wait_prepare`, `tcp_connection_wait_name`, `syscall_unix_accept_take` | one look under the pipe lock: some of the bytes taken, or for accept the first connection in the queue (a change, which ends a wait when a page of room comes of it), end of file once the write end is closed, or the pipe named and the flag set before the lock is let go | the user copy and its fault -- irrelevant to `NoLostWakeup`: a read that faults takes what it copied, one of the model's reads, or nothing, which ends no wait; the pages of the ring -- irrelevant to `NoLostWakeup`: a read only gives pages back; sendfile's one step (`syscall_pipe_step`) and the ppoll look of one pipe end (`syscall_pipe_poll_wait`) -- irrelevant to `NoLostWakeup`: they name the pipe through the same `pipe_put_waiting` under the same lock, or name none when it is ready, which reruns the call at once | `2fbd0840c705` |
| `WriterLook` | `syscall_pipe_io`, `syscall_pipe_transfer`, `pipe_write_amount`, `pipe_produce`, `pipe_end_close`, `pipe_end_mark`, `pipe_put_waiting`, `pipe_put_changed`, `syscall_unix_connect_queue` | one look under the pipe lock: all of the write that is left, or what fits of a long one, or for connect one more in the queue, or the pipe named for room; after the last write the write end's close, which is a change too | a page that cannot be had -- irrelevant to `NoLostWakeup`: the call answers `ENOMEM` or what it has put, and does not wait; EPIPE and the read end's close -- irrelevant to `NoLostWakeup`: a writer that finds the reader gone does not wait, and the model's reader never closes (the free of a listener's pipe wakes a connect that waits, `pipe_free`); a signal or `O_NONBLOCK` that ends the call instead of a wait -- irrelevant to `NoLostWakeup`: the name it leaves only costs a later walk | `fab962150c5b` |
| `PollScan` | `syscall_pipe_poll_mask`, `pipe_poll_state`, `pipe_poll_publish`, `pipe_owner_release` | the lockless read of the published state; ready reads, not ready takes the locked look | the other bits of the mask and the scan's other descriptors -- irrelevant to `NoLostWakeup`: only the reader's own wait decides a sleep, and that decision is under the lock | `51a32037663b` |
| `Name` | negative variant only: the name written after the pipe lock is let go | the window between the look and the name | nothing | `e3b0c44298fc` |
| `Block` | `kernel_process_pipe_park`, `kernel_process_sleep_in_place`, `kernel_process_ext2_limited_park`, `kernel_process_block_to_idle`, `kernel_syscall_block_return`, `kernel_process_block_pipe`, `kernel_process_block_current`, `kernel_process_block_would_miss` | the Blocked publication under the run lock; with `RECHECK`, a name a wake already took reruns the call instead | the successor choice and the switch -- modelled elsewhere: `Wait4Block.Wait4Block`; a caught signal pending at the publication -- modelled elsewhere: `Wait4Block.SendSignal`; ext2 fatal selection -- irrelevant to `NoLostWakeup`: ext2 fatal and keyed branches apply only to filesystem wait reasons, and the pipe name is still rechecked under the run lock | `32d1661855df` |
| `Walk` | `kernel_process_pipe_wake`, `scheduled_process_wake`, `tcp_connection_release_due` | under the run lock every record naming the pipe loses the name, and one Blocked on `Pipe` or `PipeIo` becomes Ready to look again | records naming another pipe or none -- irrelevant to `NoLostWakeup`: the walk leaves them alone; Free and Constructing records -- irrelevant to `NoLostWakeup`: neither can have named a pipe | `b265359af1d6` |

Properties:

- `NoLostWakeup`: a sleeper beside what it waits for -- a byte or end of file
  for the reader, room for the writer -- is still named, and the other side
  is on its way to the walk that wakes it.
- `AllRead` (liveness, TLC only): every byte written is read, then end of
  file, under weak fairness of every step.

## SignalDelivery.tla -- one place decides delivery (#1000)

One process, one sender, one blocking call: a plain sleeping call, one under
`SA_RESTART`, or rt_sigsuspend, which swaps the mask for the call. After it
the process computes without syscalls. The sender raises one signal, caught
or terminating, at any point. The kernel decides delivery in
`signal_deliver`, entered at a syscall's return, at a Block that a caught
signal interrupted, and at every other return to EL0. This model holds the
rule; Wait4Block.tla holds the wait4 windows around it.

The four unfixed variants are the kernel before the fixes that function now
holds together. `nowake` is before #726: a signal does not wake a sleeper,
so it sleeps with the signal pending (`NoSleepWithSignal`). `noirqdeliver` is
before #628: a handler runs only at a syscall return, so a computing process
never runs it (`NoMissedReturn`). `noirqterm` is before #949: a terminating
signal ends the process only at a syscall (`NoMissedReturn`). `restarttwice`
is a restart that leaves the signal pending, so the rerun restarts again
(`RestartOnce`).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Send` | `kernel_process_signal_deliver_to` | a signal becomes pending, and a process asleep in the call is woken to rerun it | which signal, its sender and siginfo -- irrelevant to `NeverLost`: only whether a caught or a terminating signal is pending decides delivery; the run-lock re-check of a signal raised between the decision and the Blocked publication -- modelled elsewhere: `Wait4Block.Wait4Block` | `11681c8d0368` |
| `Call` | `syscall_block_interrupt`, `syscall_signal_resume`, `signal_deliver`, `syscall_never_restarts` | the call's entry selects process termination for a terminating signal; its Block return sleeps, or with a caught signal pending rewinds it under `SA_RESTART` or answers EINTR, the handler entered first | nanosleep's remaining-time write and its EFAULT -- irrelevant to `HandlerBeforeEintr`: it changes the value the call answers, not when the handler runs; descriptor teardown after selecting termination -- irrelevant to `HandlerBeforeEintr`: that branch returns no EINTR to EL0 | `92f6f1aef580` |
| `Complete` | `syscall_signal_deliver_into`, `signal_deliver` | the wait ends of its own accord, and the syscall's return takes a caught signal pending by then or ends rt_sigsuspend's mask swap | what ended the wait -- irrelevant to `NeverLost`: any end returns through the same function | `ca16748e4e6b` |
| `HandlerReturn` | `syscall_signal_return_into` | rt_sigreturn puts the frame and the mask back; a call interrupted without a restart now shows its EINTR | the frame checks that end the process by SIGSEGV -- irrelevant to `NeverLost`: the signal was already taken by the handler entry | `0f82aa3132b1` |
| `Tick` | `kernel_signal_return_deliver`, `signal_deliver`, `signal_resumes_at_svc` | a return to EL0 while the process computes ends it for a terminating signal and enters the handler for a caught one | a frame resuming at an SVC, which leaves a caught signal pending -- modelled elsewhere: `Wait4Block.TickDeliver` | `f91cbb0bc2d0` |
| `Done` | the end of the run: nothing more is raised | the signal is gone and the process computes or has ended | nothing | `e3b0c44298fc` |

Properties:

- `NeverLost`: a raised signal stays pending until a handler ran or the
  process ended (TakenSignal's rule).
- `NoSleepWithSignal`: no process sleeps in the call with a caught signal
  pending.
- `RestartOnce`: a call is rewound at most once for its signal.
- `HandlerBeforeEintr`: the call's EINTR is seen only after the handler ran.
- `SuspendEnds`: rt_sigsuspend's mask is not in force once the process
  computes again.
- `NoMissedReturn`: every return to EL0 takes what it can deliver.

## SlotPool.tla -- scratch pools with more holders than cores (#993)

Four operations on one core, one slot per pool (a cycle needs only every slot
held), and a tick that may switch at
any step: holders outnumber cores, which a kernel with `KERNEL_PREEMPTIBLE`
at 0 never sees. An acquire that finds a pool full retries with interrupts
unmasked, so what it waits on is a switch, not a sleep.

`NoDeadlock` says some operation can always move; `EveryAcquireEnds` says each
finishes. `slotfirst` is the tree before #993, a write taking `SyscallSlot`
and then the mutation lock while mkdir takes them the other way round.
`allslotfirst` is the other cure, and breaks through the reader count: a
mutator holding the lock waits for a reader, the reader for a slot, and the
slots are held by mutators waiting for the lock. `innerouter` is a holder of
the inner pool taking the outer one. `masked` keeps the kernel's order but
retries with interrupts masked, so the spinner keeps the core and
`EveryAcquireEnds` breaks. The order itself is checked over
the source by `scripts/check_slot_pool_entries.py`.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Step` | `block_device_take_unaccounted`, `syscall_slot_acquire`, `ext2_slot_acquire`, `block_slot_acquire`, `block_slot_acquire_from`, `ext2_mutation_take`, `ext2_mkdir_mutation_take`, `ext2_mutation_try_take`, `ext2_mkdir_wait_for_drain`, `kernel_process_ext2_drain_park`, `kernel_process_ext2_limited_park`, `ext2_mutation_check_drain`, `ext2_mutation_drain_readers`, `kernel_ext2_drain_sleep`, `kernel_process_ext2_drain_sleep`, `ext2_read_admit`, `syscall_ext2_write_locked` | one successful acquire of the next resource in the operation's order, the mutator's wait for readers as a step of its own, holding the mutation lock and no scratch slot while parked | the CPU hints of the block slot and the ext2 slot -- irrelevant to `NoDeadlock`: they only choose which free word to try first; the exec pools `process_image_slot_acquire` and `exec_window_slot_acquire` -- irrelevant to `NoDeadlock`: they sit outside `Ext2Slot` exactly as `SyscallSlot` does and no process holding them waits for the mutation lock, which the source check enforces; TaskMutexes taken below `BlockSlot` -- irrelevant to `NoDeadlock`: their holders take no slot, which the source check enforces; the ordinary ext2 writer mutex park -- irrelevant to `NoDeadlock`: it holds neither a slot nor the mutation lock while asleep; retained position and inode mutex ordering -- irrelevant to `NoDeadlock`: its transitions contain only scratch-pool resources. The new mutex ordering is checked separately by ranked guards and the guarded-departure build check | `14441496db42` |
| `FullPass` | `slot_pool_wait_note`, `ext2_slot_acquire` | the first pass that found every slot held is counted once per acquire | later passes -- irrelevant to `NoDeadlock`: a failed compare-exchange changes nothing | `22f54ca6ad1e` |
| `Finish` | `slot_pool_wait_release`, `syscall_slot_release`, `ext2_slot_release`, `block_slot_release`, `ext2_mutation_give`, `kernel_ext2_mutation_give`, `ext2_read_leave` | everything the operation holds becomes free | the order of the releases and the subsequent ordinary waiter notification -- irrelevant to `NoDeadlock`: they only enable others | `0fe133714ee3` |
| `Switch` | `slot_pool_wait_arm`, `slot_pool_wait_finish`, `kernel_process_task_mutex_park` | (#1586) in the sleep variants a wait for T or for a full pool gives up the core, which the sleep does through the frame-free park; in the others, the tick's switch at IRQ return, which no kernel code performs before the EL1 switch stage | which process comes next -- irrelevant to `EveryAcquireEnds`: the run queue serves every Ready process in bounded rounds | `555e999c88db` |

## CloneParentWalk.tla -- an ordinary parent walk and later reap (#1513)

Three process roles share the check: the parent, its constructing child and
the parent's own parent, which reaps it. The model follows one parent record
and root incarnation on two CPUs. The walk requires the clone CPU to retain its parent-stack claim. The
wrapper ends its walk authority before either clone result reaches the
later install or rollback transition. A peer can reserve that parent after
clone success and physical stack departure. Rollback restores the parent on
the clone CPU. Both outcomes allow the same parent to exit, leave its
stack, and pass through the ordinary reaper.

`WalkRootLive` requires the parent root to remain live during the walk.
The early-leave control weakens only the clone stack departure admission.
It permits the still-walking parent to run on the peer and then follows the
same exit and reap steps to violate the invariant. TLC must take each
removal action in the fixed variant, witnessing a completed reap after
install, rollback before the first leaf, and rollback after observing a
leaf. These are reachability witnesses. The safety check covers one representative leaf
observation; descriptor contents, reference accounting, remote walkers,
translation hardware and slot reuse are outside its state space.

| Action | Kernel functions | What it abstracts | Dropped | Reviewed |
| --- | --- | --- | --- | --- |
| `Begin` | `kernel_process_clone_begin` | the constructing child becomes current while the clone CPU retains the parent stack | the Restart arm (#2401) -- irrelevant to `WalkRootLive`: it creates no child and releases no stack; other clone resources -- irrelevant to `WalkRootLive`: these do not release the parent stack claim | `e2181b5223d1` |
| `WalkLeaf` | `process_image_clone_vm_begin_constructing`, `process_image_clone_vm_begin` | a representative source PTE observation through the borrowed parent walk authority | leaf descriptors and counts -- irrelevant to `WalkRootLive`: the modeled lifetime depends on the parent root identity and admission | `44f273e71f4f` |
| `EndWalk` | `process_image_clone_vm_begin_constructing` | success or failure leaves the parent walk before the caller installs or rolls back the child | a lookup that fails before minting the authority -- irrelevant to `WalkRootLive`: it makes no source observation and leaves no authority behind | `13c6e291bfa4` |
| `Install` | `kernel_process_clone_context_install` | the child installs its frame and the suspended parent becomes Ready while the claim is retained | the frame bytes -- irrelevant to `WalkRootLive`: frame contents do not release the stack claim | `1c2a99c583bb` |
| `Rollback` | `kernel_process_clone_rollback` | the clone CPU restores its parent after ending the walk | child resource cleanup -- irrelevant to `WalkRootLive`: it does not retire the parent's root | `dbc7eb32afbc` |
| `LeaveCloneStack`, `HandoffParent` | `kernel_process_stack_switch_complete`, `kernel_process_stack_switch_claim` | a physical stack handoff releases the outgoing claim and installs the selected stack | alternative interruption and handoff routes -- modelled elsewhere: `StackOwnership.SwitchComplete` | `463f78e2db63` |
| `ReserveParent` | `kernel_process_schedule`, `kernel_process_secondary_start` | a peer reserves the Ready parent only after its stack is free | affinity -- irrelevant to `WalkRootLive`: the model permits any peer once the stack is free | `1e85865fbc2b` |
| `ParentExit` | `kernel_process_child_exit` | the running parent exits and still owns its stack | parent notifications -- irrelevant to `WalkRootLive`: the model already lets its own parent attempt the reap | `7de176229276` |
| `LeaveExitedStack` | `kernel_process_stack_idle_complete` | departing the exited parent's stack ends its claim | successor selection -- modelled elsewhere: `StackOwnership.IdleEnter` | `5478de59c0cd` |
| `ReaperTake` | `kernel_syscall_wait4_deliver`, `kernel_process_reap_zombie`, `scheduled_process_exited_take` | ordinary wait4 reaps the selected Exited record with no stack owner | wait4 child selection -- irrelevant to `WalkRootLive`: the model starts with one fixed parent and its own parent as the reaper; competing reapers and record reuse -- modelled elsewhere: `RecordLifetime.ReaperTake` | `d63beb6cfab4` |
| `RetireParentRoot` | `address_space_release_reapable_root`, `address_space_finish_reapable_root` | the ordinary reaper retires the same root and finishes backing retirement | sparse owner matching, the ASID invalidation, and intermediate table/backing phases -- irrelevant to `WalkRootLive`: each follows the same already-admitted reaper and no modeled clone start intervenes. The model does not inspect the owner list or hardware walks | `3a0561b740ea` |
| `RemoveAfterInstall`, `RemoveAfterEarlyRollback`, `RemoveAfterWalkRollback` | `scheduled_process_reap_remove` | ordinary removal after completed root retirement, with separate coverage by clone outcome | slot reuse -- modelled elsewhere: `RecordLifetime.SlotReuse` | `6fefef023430` |

## RecordLifetime.tla -- a process record read while another CPU reaps it (#482)

One record, one reader, two reapers, and the process's own execve. The
reader is a scheduler walk, an interrupt-side wake or procfs's snapshot: it
holds the process-run lock, probes the record live, lets the pool's view
go, and reads through the pointer. The reaper tears down what the exited
process owned, then removes the record from the pool. execve rewrites the
live record's command line, which the snapshot copies (#618).

Six variants:

- `REMOVE_UNDER_LOCK = FALSE` is the kernel before #482. The removal ran
  outside the run lock, and TLC finds a read of a freed record in five
  steps: exit, probe, teardown, remove, read.
- `REMOVE_UNDER_LOCK = TRUE` is the fix, and `ReadsOnlyLiveRecords` holds.
- `READER_HOLDS_LOCK = FALSE`, with the fix in place, breaks the assumption
  the fix rests on: that a reader of another process's record holds the run
  lock from probe to read. The type system enforces the removal's half, the
  guard `scheduled_process_slot_remove` requires. It does not enforce the
  reader's half in the historical shape. Guard-derived pointers now enforce
  both halves; this counterfactual variant checks the protocol assumption.
  procfs's snapshot was such a reader until #618.
- `EXEC_WRITES_UNDER_LOCK = FALSE` is execve rewriting the command line
  outside the run lock. The rewrite is then two steps, and a locked reader
  copies between them: TLC reports `NoTornRead` in three steps.
- `TAKE_EXCLUSIVE = FALSE` is the kernel before #1294: the take leaves the
  record Exited, a second reaper takes it in the gap before the first one's
  removal, and TLC reports `TeardownOnce`. The `takesharedfree` variant is the
  same kernel with that invariant left out: TLC goes on to `FreesOnlyItsOwn`,
  the second removal freeing the slot's next occupant.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `ReaderProbe`, `ReaderMiss`, `ReaderRead` | `kernel_process_secondary_start`, `kernel_process_next_ready`, `kernel_process_tick_wake_scan`, `scheduled_process_diagnostic_snapshot`, `kernel_process_session_get`, via `scheduled_process_record_locked` (including the snapshot under the same run lock) | the probe retains its pool view and answers Found or Absent; the caller transfers the record-reference loan to the existing run guard and releases the view; the read comes later under that same guard; a queue link (#2154) is followed under one hold of that guard, and `scheduled_process_slot_remove` takes a record off its queues before it frees it | which reader reads and what it reads besides the command line -- irrelevant to `ReadsOnlyLiveRecords`: the property depends only on whether the record was freed before the read; the monitor's `ps` and `proc`, which read with no lock -- irrelevant to `ReadsOnlyLiveRecords`: they run with every other CPU stopped, so no reap can land during the read; the snapshot's resident page count, read since #1071 after the run unlock from process-image handle words copied under it -- irrelevant to `ReadsOnlyLiveRecords`: it reads the image pool through a generation-checked pin, never the process record, and a freed image reads as 0 | `59ec18556882` |
| `ReaperTake`, `ReaperMiss`, `SecondReaperTake`, `SecondReaperMiss` | `scheduled_process_exited_take`, `kernel_process_reap_zombie` | the take under the run lock, moving the record to Reaping since #1294, with the unlink in the same hold; a reaper whose take finds no Exited record does nothing | the search that found the zombie, in an earlier hold -- irrelevant to `TeardownOnce`: both reapers are modelled as already holding its handle, which is the worst case; the stack-owner fail-stop in the take -- modelled elsewhere: `StackOwnership.Wait4Reap` | `341672b52f86` |
| `SlotReuse` | `scheduled_process_alloc` | the pool hands the freed slot to a new process, with a new generation | everything else of allocation -- irrelevant to `FreesOnlyItsOwn`: only that the slot has a new occupant matters | `59f1b0dbeaa6` |
| `ReaperTeardown`, `SecondReaperTeardown` | `scheduled_process_reap_teardown` | frees what only the exited process owned before taking the run lock; the consumed Reapable state names the same record generation as the owner; ordinary success carries completed root retirement to removal | the destructive loan effect -- irrelevant to `RecordInvariants`: it rejects stale derived references at compile time; the root phase and legacy no-root outcome -- irrelevant to `RecordInvariants`: the abstraction tracks the record generation, not page-table contents | `1cd2d763e800` |
| `ReaperRemove`, `SecondReaperRemove` | `scheduled_process_reap_remove`, `scheduled_process_reap_remove_legacy`, `scheduled_process_reap_remove_record`, `scheduled_process_slot_remove` | resets and removes the record, under the run-lock guard since #482; since #745 the removal takes the record's Held permission back out of its RegionPool slot (once; a second removal finds it not Held), scrubs and frees it | releasing the placement pin (#686), and (#672) taking the stack backing bundle out of the record's `stack` place under the pool lock before the record goes -- irrelevant to `RecordInvariants`: both end a token held in the live record and read or free no other record; the record made from a free slot, under the same holds, for a stack that waits for its flush (#2738) -- irrelevant to `RecordInvariants`: it is a new generation of the slot, as `SlotReuse` is, and holds no process state | `01b9964cb626` |
| `Exit` | `kernel_process_child_exit` | the process becomes a zombie | the rest of exit -- irrelevant to `ReadsOnlyLiveRecords`: only the zombie state lets a reaper start, and nothing else in exit frees the record | `7de176229276` |
| `ExecWrite`, `ExecWriteEnd` | `syscall_execve_current_with`, `scheduled_process_set_command_line` | the live process's command line is replaced in one critical section under the run lock; `ExecWriteEnd` is the second half only the unfixed variant takes | the inode and pending flag written in the same hold -- irrelevant to `NoTornRead`: no reader copies them; copying and validating argv in the exec's own pages and private syscall scratch before the hold -- irrelevant to `NoTornRead`: it does not write the shared process record | `bffc5ed10806` |

### Checked against real runs

StackOwnershipTrace.tla holds the reaper's half of this model (#647): a
record is removed only once it is Exited (`Wait4Reap`'s enabling
condition), and the removal is a step of its own hold of the run lock,
never made with none held (`REMOVE_UNDER_LOCK`: an unlocked hold may change
nothing). The model itself is not instantiated. The controls
plant a removal with no lock held and the removal of a live record.

Much narrower than the model. The reader's half, the probe and the read
through the pointer, changes no protocol state, so nothing is recorded and a
PASS says nothing about `READER_HOLDS_LOCK`. Nor is execve's command-line
rewrite (`EXEC_WRITES_UNDER_LOCK`) observed: the record carries no image
generation. The teardown is not observed either, since it is not a change of
process state, pool membership or core.

## LogRing.tla -- the multi-writer kernel log ring (#613)

The design of docs/LOG_RING_DESIGN.md (option B, records spanning several
slots), checked before its code and now implemented by
`kernel/printk/log.tkb` (slice 5: every CPU writes, syslog on any CPU the
reader). N slots; sequence s lives in slot s % N, and each
slot has one state word (seq, state) and, beside it, an owner field (span,
with the cpu). Since #1585 (D35, Linux printk_ringbuffer's layout) the
owner field is not in the CAS word: the token's holder writes it with the
text, before the commit's release, and the reader reads it with the text,
after its acquire of the state. A writer reserves k slots with
one CAS on `head`, then claims each slot by a CAS from its previous
occupant -- finished (Committed or Discarded) and older, or Free -- to
(s, Reserved); its Write gives the first slot span k and the others the
continuation mark (span 0). A previous occupant still Reserved -- a stalled
writer -- or a newer one makes the claim Refused: the writer reports every
sequence of the record lost, discards the slots it already claimed, and
holds no token. It writes the text, then commits each slot by a release
CAS, continuations first. The one reader acquire-loads a slot word, copies,
and re-loads it, for the first slot and then the continuation; anything
else is reported lost by sequence. Overwrite is oldest-first by
construction (a claim of s replaces an older record).

Bound: writers 2 or 3, N = 2, 3 or 4 slots, records of k <= 2 slots,
sequences below 6 (`MAXSEQ`). Variant `fixed` is 3 writers on 3 slots (3.2
million states, about a minute in one TLC worker); `fixed4` is 2 writers on
4 slots and `fixed2` 2 writers on 2. The model is sequentially consistent;
the AArch64 orderings it relies on are the LogRing litmus tests
(`litmus/README.md`), tied to the emitted instructions.

Invariants: `NoTornRead` (no returned copy holds text of another record),
`NoSilentLoss` (every sequence the reader has passed was returned or
reported lost), `NoDoubleOwner` (no slot held by two writers' tokens),
`NoNeedlessRefusal` (a claim is refused only for a writer still holding
the slot or a newer record in it).

Unfixed controls, each a constant, each failing in TLC:

- `aba` (`SEQ_IN_WORD = FALSE`): the state word carries no sequence; a slot
  reused and committed again between the reader's two loads passes the
  re-check. `NoTornRead`, 13 steps.
- `trustreserved`: the reader accepts a Reserved slot and copies text not
  yet written. Since #1585 the claim CAS leaves the owner field to Write,
  so a Reserved first slot shows the old span and is skipped; the tear is a
  two-slot record whose continuation is still Reserved. `NoTornRead`,
  9 steps.
- `noprev` (`CHECK_PREV = FALSE`): a claim ignores the previous occupant
  and takes a slot a stalled writer still holds. `NoDoubleOwner`, 7 steps.
- `contnoseq` (`CONT_SEQ = FALSE`): the reader accepts any committed
  continuation mark; after it re-checked the first slot, the record is
  overwritten by a later two-slot record, and the reader takes that
  record's continuation as its own. `NoTornRead`, 20 steps.
- `silentrefuse` (`REPORT_REFUSAL = FALSE`): a refused writer discards its
  claimed slots without reporting, and the reader skips Discarded slots as
  already reported. `NoSilentLoss`, 10 steps.
- `exactprev` (`PREV_EXACT = TRUE`): the first design, in which a claim of
  s required exactly (s - N, finished), or Free only on the first turn. A
  refused claim leaves its slot holding an older turn, so every later turn
  of that slot is refused for ever. Found writing the code (slice 4): the
  boot probe's held reservation poisoned slot 0. `NoNeedlessRefusal`, 4
  steps: one writer reserves 0..1, another 2, and the claim of 2 finds slot
  0 Free.
- `noheadcheck` (GitHub issue #1585, `SEQ_MOD = 4`, `HEAD_CHECK = FALSE`):
  the state word keeps the sequence modulo two turns of a two-slot ring, as
  RV32's 30-bit field keeps it modulo 2^22 turns, and the reader trusts its
  re-load. A slot reused twice and committed again during the copy passes
  the re-check. `NoTornRead`, 15 steps.

`narrowseq` is the same narrow field with the head check (`HEAD_CHECK`):
after its copy the reader requires the 64-bit head to be at most one ring
past the record, and a Discarded slot counts as the writer's report only
then. It passes `NoTornRead` for the sequences below `SEQ_MOD`. At and above
it lies the residual bound the head check does not remove: a slot left
unclaimed for `SEQ_MOD / N` turns, every claim refused behind a stalled
writer, holds a finished record whose truncated sequence matches the
reader's, so the reader returns it (`NoTornRead`) or skips it as reported
(`NoSilentLoss`). TLC finds both when the judgement is not limited
(`Fresh`). In the kernel the bound is 2^30 / slot count turns (2^22) on
RV32 and 2^54 on AArch64. `kernel_log_seq_older` in kernel/printk/log.tkb
states it. Every other variant keeps `SEQ_MOD` above `MAXSEQ`, so the field
never wraps in them. `contnoseq` runs without the head check, which would
otherwise also catch the overwritten continuation.

### LogRingHead.tla -- the 64-bit head on a 32-bit target (#1585, D35-1)

LogRing.tla takes `head` as one counter. This module checks the two-word
form of that counter on its own, with a four-value low word. The writer
advances lo by CAS, and only the advance that wraps lo stores hi + 1. The
reader loads hi, lo, hi and retries if the two hi differ, or if the value
is below its previous view. `ViewOk` requires each view to be:

- never ahead of the head;
- never below the previous view;
- not below the head at the read's start, except in two cases. A first
  view taken while a wrap's hi store is pending is one lap behind. A view
  taken a whole lap after the previous one may also be a lap behind; in
  log.tkb both make the overtaken check report the record lost.

The model assumes no second wrap before the first wrap's hi store
(`WrapOk`), which is the residual bound: on RV32, a writer stalled for
2^32 advances. The `fixed` run passes. Each control fails `ViewOk`:

- `noback`: no backwards check. A view behind the previous one is
  accepted.
- `nohi`: the second hi is used without being compared to the first. That
  value can be ahead of the head.

kernel/lib/atomic_u64_word.tkb holds the API, with one native
64-bit word on AArch64 and AMD64. kernel/arch/riscv/kernel/atomic_u64.tkb is the
two-word form this model checks (#1601): `atomic_u64_advance_acq_rel` is
`Reserve` plus `StoreHi`, `atomic_u64_load`/`_load_since` are `LoadHi1`,
`LoadLo`, `LoadHi2`. It defines no `atomic_u64_store`, which the model does
not cover; an RV32 store caller fails to compile (#1921 adds a checked
store).

### Checked against real runs: LogRingTrace.tla (#656, host side only)

`LogRingTrace.tla` INSTANCEs this model with the kernel's slot count and a
`MAXSEQ` wide enough for a window, in the shape of `StackOwnershipTrace.tla`.
A window is one stream of events per writing CPU, in program order, and one
for the reader; each event is one action of `Next` with the record, slot
index and the slot word it observed. No CPU-global order is recorded: TLC
looks for an interleaving of the streams that is a behaviour of this model
with every observed word equal to the model's. `scripts/validate_log_ring_trace.py`
only parses (wire format and opening-state conventions in its docstring),
and refuses before TLC a record wider than K = 2. The TLC controls
(`scripts/log_ring_trace_tlc_controls.py`, in `make modelcheck`) refuse a
torn read, a silent loss and a double owner, the last also with the claim's
guard removed (`CHECK_PREV = FALSE`), where the model breaks
`NoDoubleOwner`. The kernel does not record windows yet; the only input
is `kernel/tests/qemu/log_ring_trace_synthetic.window`, written by hand.
Measured on simulated windows: writer streams alone check in seconds (4
CPUs x 8 records, 12 s), but a reader stream beside them multiplies the
interleavings TLC must try (3 CPUs x 5 records with a 15-record read did
not finish in 180 s), so a recorded window needs some order between
streams, or a short read.

Found while writing it: the kernel reader skips a continuation whose first
slot is gone (`KernelLogSlotView::Continuation` -> `Skipped(1)`) without
counting it, where `ReadHead` reports it lost; the control "a stray
continuation skipped uncounted" is that shape.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Reserve` | `kernel_log_reserve` | one compare-swap on the head takes k sequences, retried from the value a failed swap observed | the head's load before the swap -- irrelevant to `NoDoubleOwner`: only the swap decides, the load seeds its expected value | `d6aff068cf64` |
| `Claim`, `Refuse` | `kernel_log_reserve`, `kernel_log_claim`, `kernel_log_previous_done`, `kernel_log_discard_slots` | the occupant's load, the compare-swap from it to (s, Reserved) when it is finished and older or Free, and on refusal the claimed slots Discarded and the record's sequences counted in `kernel_log_discarded` | the reserving core in the state word -- irrelevant to `NoTornRead`: the reader compares whole words, so a further field only narrows what matches | `d277cc05c806` |
| `Write` | `kernel_log_write` | each slot's text words, then the first slot's tick and metadata, all before the commit | packing the staged line's bytes into words -- irrelevant to `NoTornRead`: the model's text is one value per slot and each word store lands in its own slot | `bbe5824647d2` |
| `Commit`, `CommitLost` | `kernel_log_commit`, `kernel_log_discard` | release compare-swap (s, Reserved) to (s, Committed), continuations first and the first slot last; a failed swap is counted in `kernel_log_commit_lost` | giving a whole token up (`kernel_log_discard`) -- modelled elsewhere: `Refuse` | `030b271b608e` |
| `ReadHead`, `HeadCopy`, `HeadCheck`, `ContCopy`, `ContCheck` | `kernel_log_snapshot_build`, `kernel_log_snapshot_record`, `kernel_log_slot_view`, `kernel_log_still`, `kernel_log_copy_slot_text` | the first slot's acquire load and classification, the text copy, its re-load; each continuation's load, copy and re-load; Discarded skipped as reported, anything else counted lost | records of more than two slots -- irrelevant to `NoTornRead`: each further continuation is the same `ContCopy`, `ContCheck` pair on its own slot; the snapshot's headers and timestamp formatting -- irrelevant to `NoTornRead`: derived from fields read between the two loads | `45c925da7f81` |
The ring's shared words, checked against the compiled kernels
(`docs/MODEL_STATE_CHECK.md`, #2141):

| Variable | Kernel state | Changed in |
| --- | --- | --- |
| `head` | `kernel_log_head` | one atomic read-modify-write |
| `word` | `kernel_log_slots` | one atomic read-modify-write |
| `word` | `kernel_log_owner` | hold of `LogReservation` |
| `text` | `kernel_log_text`, `kernel_log_ticks`, `kernel_log_meta` | hold of `LogReservation` |
| `reported` | `kernel_log_discarded` | one atomic read-modify-write |
| `reported` | `kernel_log_last_discarded` | one atomic operation |
| `wpc` | none: each writer's program counter | - |
| `wseq` | none: the writer's reservation token and locals | - |
| `wk` | none: the writer's reservation token and locals | - |
| `wi` | none: the writer's loop locals | - |
| `rpc` | none: the reader's program counter | - |
| `rnext` | none: the reader's cursor, in its locals | - |
| `rspan` | none: the reader's locals | - |
| `copyH` | none: the reader's copy | - |
| `copyC` | none: the reader's copy | - |
| `returned` | none: ghost, what the reader returned | - |
| `tornReturned` | none: ghost, for `NoTornRead` | - |
| `needless` | none: ghost, for `NoNeedlessRefusal` | - |

| Accessor | Why its callers are the writers |
| --- | --- |
| `kernel_log_head_advance` | the head's one compare-swap; the caller reserves |
| `kernel_log_note_given_up` | a writer's report of the sequences it gave up; the caller refuses or discards |

These write that state and perform no action of the model, or one of another row:

| Writes with no action | Variables | Why it needs none | Reviewed |
| --- | --- | --- | --- |
| `kernel_log_init` | `head`, `word`, `reported` | irrelevant to `NoTornRead`: the boot reset, before any other CPU writes or reads, and the model starts at `Init` | `fcaa8be8c7de` |
| `kernel_log_discard` | `reported` | modelled elsewhere: `LogRing.Refuse` | `1202b81a80ba` |

Slice 4 adds the table when the ring code lands (`Reserve`, `Claim`,
`Refuse` to the reservation function; `Write` to the token's text writes;
`Commit` to the commit; the reader's actions to the syslog and DDB
readers), and `CommitLost` stays allow-listed in `coverage_allow.txt` as an
action only `noprev` takes.

## TcpAccept.tla -- a listener, its backlog and its accept queue (#1371, #1953, #1957)

A SYN makes a child connection that the listener counts, unless it has as
many as its backlog admits. The child answers SYN-ACK and sends it again
`RETRIES` = 2 times (the kernel's `TCP_SYN_ACK_RETRIES` is 5; the shape does
not depend on the number); past that it ends and leaves the listener. The
peer's final ACK, or a segment with data, which carries it, completes the
child, and accept(2) takes it. Since #1957 only the pump receives, so one
action takes one segment, whoever waits for it.

Two peers ask one listener that admits one child, as `listen(fd, 0)` does.
P1 goes on with its handshake; P2 sends SYNs and never answers. The network
delays every segment and, with `NETLOSS`, may lose any.

A child that gave up is gone, as Linux's request socket is once it expired:
the peer that then sends its ACK, and counts itself connected, gets a reset.
`forget` (`RESETNOBODY = FALSE`) is a kernel without that reset, which left
such a peer to wait for ever (#876). `busydrop` (`KEEP = FALSE`) drops a
segment whose connection's lock is held, as every receive waiter did before
#1957: an ACK that has arrived does not complete its child (#1371), and
`busydroplive` shows, without any loss on the network, that nothing draws
that ACK again after the last retransmission (#1399). `uncounted` does not
give back the place of a child that ended by itself (#1961), `completedonly`
counts completed children only, so half-open ones pass the backlog (#1954),
`earlypoll` reports POLLIN for a half-open child (#1945), and `leak` stops a
listener without closing its children (#1953).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Input` | `tcp_frame_input`, `tcp_listener_input`, `tcp_connection_input`, `tcp_listener_admit`, `tcp_child_complete`, `tcp_reset_reply` | one segment: for a child, the ACK that completes it or the SYN that asks for the SYN-ACK again; for the listener, a SYN that is admitted and makes a child, or finds the backlog full and is dropped; for nobody, a reset | sequence numbers and windows -- modelled elsewhere: `TcpConn.Receive`; a child that there is no memory for (`tcp_listener_dismiss`) -- irrelevant to `CountExact`: its place is given back in the same step | `3b583512b78f` |
| `Retry` | `tcp_output`, `tcp_retry_limit`, `tcp_connection_end`, `tcp_child_leave` | the retransmission time of a child that waits for the ACK: the SYN-ACK again, or past the limit the end of the child, which leaves the listener's count | the intervals -- irrelevant to `NoForgottenPeer`: they only order steps that the model already interleaves | `abe2e3389b54` |
| `BusyDrop` | the two variants without `Keep` only: the drop that `tcp_connection_keep` replaces | a segment whose connection's lock is held is gone | the kept segment -- modelled elsewhere: `TcpBacklog.Keep` | `756bc79ae1d3` |
| `Accept` | `syscall_accept_take`, `tcp_listener_oldest`, `tcp_child_leave` | under the listener's lock a completed child leaves the queue and the count | which of several it takes -- irrelevant to `PollMeansQueued`: any completed one answers; the sleep of an accept that finds none -- modelled elsewhere: `PipeWait.Block` | `7097128c154d` |
| `Stop` | `tcp_connection_close_ask`, `unified_listener_stop` | shutdown(SHUT_RD) or the last close asks for the end of the listener | the descriptor -- irrelevant to `NoLeak`: it holds nothing of the queue | `d1dcc8dea7f5` |
| `StopSeen` | `tcp_connection_abandon`, `tcp_listener_children_close` | the pump closes the listener and asks for the end of each child, in one step for the other steps of the pump, which alone makes children | the walk of the pool -- irrelevant to `NoLeak`: a child that leaves during it is accepted, or ended | `c1f4299b0b9a` |
| `CloseChild` | `tcp_serve`, `tcp_connection_abandon`, `tcp_send_reset` | a child that nobody accepted ends, a completed one with a reset | the wait for a child that is held -- modelled elsewhere: `TcpBacklog.AskAttention` | `479e65e18c4a` |
| `PeerSyn` | the peer's TCP stack, outside the kernel | connect()'s SYN and its repetitions | nothing | `e3b0c44298fc` |
| `PeerSynAck` | the peer's TCP stack, outside the kernel | a SYN-ACK connects P1, which answers it every time | nothing | `e3b0c44298fc` |
| `PeerReset` | the peer's TCP stack, outside the kernel | a reset ends the peer's connection | nothing | `e3b0c44298fc` |
| `LoseToL`, `LoseToP` | the network, and the drops that the boot fixture injects | a segment never arrives | nothing | `e3b0c44298fc` |

Properties:

- `NoForgottenPeer` (#876): a segment of a peer that counts itself connected
  is taken by its child or answered by a reset, never dropped in silence.
- `DeliveredAckCompletes` (#1371, #1399): an ACK that reaches the machine
  while the child waits for it completes the child.
- `CountExact` (#1961): the listener's count is the children it has.
- `BacklogHolds` (#1954): never more of them than the backlog admits.
- `PollMeansQueued` (#1945): POLLIN on the listener means that accept(2)
  would not wait.
- `NoLeak` (#1953): once the listener has stopped, every child that nobody
  accepted is on its way to its end.
- `PeerAnswered` (liveness, TLC only, `live` and `busydroplive`): without
  loss, a connected peer is accepted or reset in the end.
- `TypeOK`: bookkeeping sanity.

## TcpBacklog.tla -- a segment for a connection that is held (#1957)

Only the TCP pump receives, and it never waits for a connection: a system
call holds one across a user copy, and over 127.0.0.1 the pump may be called
by the very task that holds the other end. A segment for a held connection
is kept, as Linux's `sk_add_backlog` does, and somebody must take it up.
Three contexts run: a system call that holds the connection `HOLDS` = 2
times and calls the pump after each hold, a close that asks without the lock,
and the way out of an interrupt or the idle loop, which calls the pump when
something is due. `FRAMES` = 2 frames come at any time.

There are two pairs of words, and in each the one who stores the first looks
at the second afterwards, so that at least one of the two sees the other:

- `attention` and the connection's lock. The pump sets `attention` and tries
  the lock once more in its scan; the holder lets the lock go and looks at
  `attention`.
- `work` and the pump's turn. Whoever makes something to do sets `work` and
  tries for the turn; the pump lets its turn go and looks at `work`.

The model's steps see each other's stores at once. In the kernel a full
barrier stands between the store and the look in all four places
(`memory_barrier_full` in `kernel/net/tcp.tkb` and `kernel/net/tcp_pump.tkb`),
because release and acquire do not order a store before a later load.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Arrive` | the NIC and its ring | a frame is there for `net_rx_ready` to see | nothing | `e3b0c44298fc` |
| `Hold` | `tcp_connection_take`, `tcp_connection_put` | a system call has the connection's lock for as long as it likes, and calls the pump afterwards | what the call does to the connection -- irrelevant to `NothingStranded`: whatever it leaves to do is noted by the release as `attention` is | `bb90994be268` |
| `AskClosing`, `AskAttention`, `AskNote` | `tcp_connection_close_ask`, `tcp_connection_ask`, `tcp_work_note` | the last close asks without the lock: `closing`, then `attention`, then `work` | the other question, Notify -- irrelevant to `NothingStranded`: it goes the same way | `ec74bc64104b` |
| `Interrupt` | `tcp_pump_due`, `tcp_pump` | the way out of an interrupt and the idle loop call the pump when something is due | which CPU it is -- irrelevant to `NothingPutOff`: the turn is one for all of them | `b26f0b1c9929` |
| `Unlock`, `Recheck` | `tcp_connection_release`, `tcp_connection_release_due` | the lock goes, then `attention` is looked at and `work` set | the wakes -- modelled elsewhere: `PipeWait.Walk` | `b50d9903501a` |
| `LookDue`, `TakeTurn`, `Drop`, `Leave`, `Cut` | `tcp_pump`, `tcp_pass` | one context at a time is in the pump; it looks at `work` again after its turn, except when it stopped at its bound, where it leaves `work` set | the bound's numbers -- irrelevant to `NothingPutOff`: a pass may be cut at any of its rounds, and more cuts only repeat the case | `2c4120ebe1e0` |
| `Clear`, `Receive`, `Scan`, `Scanned` | `tcp_pass`, `tcp_receive_one`, `tcp_serve_due`, `tcp_due_next` | a round clears `work`, takes a frame, or looks for a connection with something to do; the pass is over when a round found nothing and nothing was noted | the timers (`tcp_due_at`) -- irrelevant to `NothingStranded`: only the pump writes that time, from what it saw under the lock | `ee10b2456e19` |
| `Try` | `tcp_connection_input`, `tcp_connection_try_take` | the lock is free, and the segment is handled unless others are kept before it, or the lock is held | the segment's effect -- modelled elsewhere: `TcpConn.Receive` | `83520d4e43be` |
| `Keep`, `Attend` | `tcp_connection_keep` | the segment goes behind the kept ones, then `attention` is set | a full backlog or no memory, which drop the segment -- irrelevant to `NothingStranded`: the peer sends it again, as after a loss on the wire (`TcpConn.Lose`) | `756bc79ae1d3` |
| `Serve`, `TakeAttention`, `Kept` | `tcp_serve_due`, `tcp_serve`, `tcp_connection_attention_take`, `tcp_kept_input`, `tcp_connection_closing_take` | the lock once more; `attention` is taken first, then every kept segment in order and the asked close | what the connection then sends -- modelled elsewhere: `TcpConn.SendAck` | `53080bb7ec68` |

Properties:

- `NothingStranded`: when every call is over, a kept segment or an asked
  close is not left with nothing that brings the pump back. `norecheck` (the
  release does not look), `nosecondlook` (the pump does not try again after
  it kept the segment) and `clearlate` (the round clears `work` after its
  scan) break it.
- `NothingPutOff`: `work` is left set only by a pass that stopped at its
  bound; otherwise what was noted would wait for the next interrupt.
  `noturncheck` (the pump does not look at `work` after its turn) breaks it.
- `InOrder`: segments are handled in the order they came. `overtake`, which
  handles one though others are kept, breaks it.
- `Handled` (liveness, TLC only, `fixed`): every segment and the close are
  handled in the end.
- `TypeOK`: bookkeeping sanity.

## TcpDue.tla -- when the TCP pump must run by itself (#1957)

Two connections, each with the time at which it has something to do, and the one
word that every tick compares, which only the pump writes. The pump sets the word
to 0, reads each connection's time and stores the earliest. A holder writes its
connection's time, lets go, and notes work when the word is 0 or later. There is
a full barrier between the two halves of either side, so the steps are
interleaved.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `HolderWrites`, `HolderLooks` | `tcp_connection_release_due`, `tcp_connection_release` | the time is written before the word is read | the lock itself -- modelled elsewhere: `TcpBacklog.Try`; what makes a time due -- irrelevant to `NothingForgotten`: any time may be written | `f7f6a5c9422a` |
| `PumpStarts`, `PumpReads`, `PumpStores` | `tcp_serve_due`, `tcp_due_next` | the word is 0 from before the first read until the earliest time is stored | the service of a connection that is due -- irrelevant to `NothingForgotten`: the pump reckons with the time that it leaves behind itself; one that is held -- modelled elsewhere: `TcpBacklog.Try` | `e3839efc353d` |

Properties:

- `NothingForgotten`: when the pump is done and no holder is between its two
  steps, each connection with a time is covered by the word or by noted work.
  `keepold` leaves the old word in place while the pump looks: a holder finds it
  earlier than its own time, notes nothing, and the pump then puts a later time
  there.

## TcpConn.tla -- one TCP connection from SYN to the last ACK (#1957)

Both ends are the kernel's: over 127.0.0.1 they really are. A connects and
writes `DATAA` segments, B listens and writes `DATAB`, each segment being one
unit of sequence space, as a SYN and a FIN are. Each program writes all it
has, reads all that the other writes, and closes at any moment after that, so
both may close at once. The receive buffer has room for `WINDOW` = 1 segment,
so that a writer meets a closed window. Segments may overtake each other and
`LOSSES` = 1 of them is lost. The retransmission timer fires when nothing is
on the way, and `EXTRA` times before that, which makes duplicates.

`fixed` has one segment and an early timer; `live` has two segments and
checks that both ends come to their end. The controls:
`noprobe`, whose writer does not ask for a closed window, so a lost window
update stops both for good; `finonce`, which does not send a FIN again;
`nowindow`, whose sender does not look at the window; `gapfin`, which takes a
FIN though data before it is missing; and `ackspent`, with segments both
ways, which this model found while the pump was written: a retransmission or a probe that counts as the
ACK that is owed. Both lie before what the peer has, so the peer may drop
them or not look at their window, and two ends that each wait for the other's
window then ask each other for ever. `oldwindow` is what the first version of
the pump did: a segment older than the last one acknowledges more, and its
window is left out as an old one. A window counts from the acknowledged
sequence number, so the window kept from before then ends beyond the room of
the peer.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Connect` | `tcp_send_syn`, `tcp_syn_sent_input` | A's SYN | choosing the port and the first sequence number -- irrelevant to `InOrder`: one connection has one pair of ports, and the numbers count from its own | `d7fcc4ae37d6` |
| `Write` | `tcp_send_room`, `tcp_send_unsent`, `tcp_send_data` | one segment within the peer's window, sent and outstanding | the wait for the acknowledgement of a small segment -- irrelevant to `BothEnd`: it only puts a write off until one comes; several segments in one write -- irrelevant to `InOrder`: they leave one after the other | `55c5a82dc1ac` |
| `Read`, `ReadEof` | `tcp_connection_read_ready`, `tcp_window_grew` | a unit leaves the buffer, and the room it makes is owed to the peer; the end is found once the buffer is empty and the FIN has come | the copy to the user -- irrelevant to `InOrder`: a fault leaves the unit in the buffer | `b8133880868f` |
| `Close` | `tcp_connection_abandon`, `tcp_connection_fin` | the FIN behind all data; the state it leads to | a close with unread data or before all is written -- irrelevant to `NoError`: it is a reset, and the programs here read everything | `3717636849d9` |
| `Resend` | `tcp_output`, `tcp_resend_first`, `tcp_retry_interval` | what is outstanding longest goes out again: the SYN, a unit, or the FIN; an ACK that is owed stays owed | the doubling interval and the give-up -- irrelevant to `BothEnd`: losses are bounded here, so a limit would never be met; the faster repetitions during a recovery (`recovering`) -- irrelevant to `InOrder`: they send the same segments sooner | `ec04e3026cf7` |
| `Probe` | `tcp_output`, `tcp_retry_start` | a writer that waits with nothing outstanding asks with a segment that lies before the peer's window | the interval -- irrelevant to `BothEnd`: it only puts the question off | `9cfe1f27ad31` |
| `SendAck` | `tcp_output`, `tcp_ack_reply`, `tcp_header_of`, `tcp_window_offer` | the ACK that is owed, with the window, whose end never moves back | the 40 ms for which an ACK may wait -- irrelevant to `BothEnd`: the action may come at any time after the segment | `6e937a75b1f5` |
| `Receive` | `tcp_segment_input`, `tcp_syn_sent_input`, `tcp_ack_input`, `tcp_acknowledged_drop`, `tcp_peer_window`, `tcp_data_input`, `tcp_time_wait`, `tcp_connection_end`, `tcp_listener_input`, `tcp_reset_reply` | one segment against the state, the window, the acknowledgement and the FIN, in the kernel's order | a segment that is accepted in part -- irrelevant to `InOrder`: a unit cannot be split here, and the kernel stores from `rcv_nxt` on; who holds the connection -- modelled elsewhere: `TcpBacklog.Try` | `939a21cdd784` |
| `TimeWaitEnd` | `tcp_output`, `tcp_serve`, `tcp_connection_free` | TIME_WAIT ends once no segment is on the way | the 60 s -- irrelevant to `NoError`: they stand for the longest life of a segment | `7dab1f9cb345` |
| `Lose` | the network, and the drops that the boot fixture injects | a segment never arrives | nothing | `e3b0c44298fc` |

Properties:

- `InOrder`: a reader gets every unit once and in order.
- `EofComplete`: the FIN is taken only after all data before it.
- `NoError`: programs that read everything see neither a reset nor an error,
  also when they close at the same time or a last ACK is lost.
- `NoOverrun`: no segment comes that the receiver said it has no room for.
- `BothEnd` (liveness, TLC only, `live`): both connections end.
- `TypeOK`: bookkeeping sanity.

## The dropped column

The terminal settings fixture records its selected reader's progress under
the same run guard at the Ready, Running, and UART read block publications.
This observation changes only a fixture word that its failure report reads.
The process models leave out that word: it is never used to choose a
successor or to change a process state, wait reason, tick list, stack
owner, or reaper decision.

#609's shared stack sat in a path StackOwnership.tla's ChildExit listed as
dropped, with no reason given. The model was right about everything it
modelled; the defect was in what it left out. So a dropped cell is either
`nothing`, or `; `-separated entries, each `<path> -- <why>`, where `<why>`
is one of three checkable forms:

- **Modelled elsewhere:** `` modelled elsewhere: `Model.Action` `` (or
  `` `Action` `` in the same model). The `.tla` must define the action.
- **Guarded:** `` guarded: `<function>` fail-stops with `<activity>` ``. The
  function must set the `KernelActivity` that `kernel_activity_name` names
  so, and it must fail-stop where the dropped path would break the model's
  property.
- **Irrelevant:** `` irrelevant to `<Property>`: <reason> ``. The section's
  `.tla` must define the property, and the reason says why the path cannot
  affect it. A dropped restriction (affinity) is the common case: the model
  already allows every step it would forbid.

`scripts/buildcheck_model_function_map.py` fails the kernel build when a function or
action named in these tables no longer exists, or when a dropped entry has
none of the three forms or names something that does not exist. A rename or
removal forces the table, and a look at the model, to be updated.

One function can reach a same-hold reservation on several paths, and a
row per function cannot tell them apart: `kernel_process_child_exit`
reserved a Ready successor that no action covered while its
`ChildExitStart` row passed (#1831). So the same check requires every call
of a reserving function (`RESERVING` in the script, today
`kernel_process_exit_reserved`) inside a function a row maps to sit right
under a `` // model action: `Model.Action` `` comment, and that action's row
to map the enclosing function (#1834). A new reservation path is refused
until someone names the action it is read against, or adds one. A caller no row maps is refused too, unless it is a test-only probe listed in the script's `UNMAPPED_CALLERS` with why.

## FixedDmaOwnership.tla -- a fixed allocation across RX and TX DMA (#596, #707)

One allocation and one explicit linear authority. A guarded stable-slot
exchange gives the CPU token to a synchronous request. Submission turns it
into a DMA token. An observed completion, including a completed error, or a
confirmed reset allows recovery; an unobserved timeout does not. A failed
reset leaves Device authority in the slot and no CPU access can follow. The
unfixed variant permits recovery on timeout and reaches a CPU access while
the device may still read or write.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `TakeCpu`, `PutCpu`, `PutDma` | `gem_pkt_take`, `gem_pkt_park`, and the guarded exchanges in `virtio_blk_receive_take`, `virtio_blk_receive_put`, `msc_csw_take`, `msc_csw_put`, `msc_data_take`, `msc_data_put`, `xhci_control_take`, and `xhci_control_put` | one serialized slot exchange and unique token storage, including a Device token stored after failed reset | lock instructions -- irrelevant to `UniqueAuthority`: the action assumes the exchange is serialized, which the driver lock must establish; buffer bytes -- irrelevant to `UniqueAuthority`: they hold no authority | `a9879f17efc0` |
| `Submit` | `gem_send_built`, `gem_tx_start`, `net_transmit`, `net_transmit_ready`, `virtio_blk_submit_owned`, `virtio_blk_submit_header`, `virtio_blk_submit_write_data`, `virtio_blk_submit_notify`, `msc_cbw_send_once`, `msc_data_send_once`, `usb_bulk_out`, `msc_csw_receive_once`, `msc_data_receive_once`, `xhci_receive_configuration`, `usb_bulk_xfer`, `usb_bulk_in`, `usb_ctrl_in` | preparation and submission transfer authority to the device | descriptor layout and cache instructions -- irrelevant to `UniqueAuthority`: neither can create another token; the device span -- irrelevant to `UniqueAuthority`: it only bounds which bytes the device may write | `933c6c7ccf34` |
| `ObserveCompletion` | `gem_tx_wait`, `gem_tx_slot_done`, `gem_tx_finish`, `virtio_blk_receive_settle_used`, `virtio_blk_used_pending`, `msc_cbw_send_once`, `msc_data_send_once`, `msc_csw_receive_once`, `msc_data_receive_once`, `xhci_receive_configuration`, `usb_bulk_xfer` | an observed final completion, including a completed error, ends writes to the request buffer | completion codes and written lengths -- irrelevant to `NoCpuAccessWhileDeviceMayWrite`: even a short final completion ends device writes, and the virtio block and READ(10) paths check length separately before reading status or copying data | `0f08d20eebdc` |
| `Timeout` | `gem_tx_wait`, `gem_tx_finish`, `gem_tx_unconfirmed`, `virtio_blk_submit_owned`, `virtio_blk_receive_settle_used`, `msc_csw_receive_once`, `msc_data_receive_once`, `xhci_receive_configuration`, `usb_bulk_xfer` | a missing completion leaves device activity possible | timer arithmetic -- irrelevant to `NoCpuAccessWhileDeviceMayWrite`: elapsed time alone does not end device writes | `d06ef96b650e` |
| `ConfirmReset` | `gem_halt`, `gem_tx_unconfirmed`, `virtio_blk_receive_settle_reset`, `virtio_blk_reset`, `virtio_used_reclaim_block_after_reset`, `virtio_queue_reclaim_block`, `msc_abort_unobserved_transfer`, `xhci_halt_and_reset` | confirmed reset ends device writes | register polling details -- irrelevant to `NoCpuAccessWhileDeviceMayWrite`: this action is enabled only after quiescence is confirmed | `588ef83a5adf` |
| `ResetFailed` | `gem_halt`, `gem_tx_unconfirmed`, `virtio_blk_receive_settle_reset`, `virtio_blk_reset`, `virtio_used_reclaim_block_after_reset`, `virtio_queue_reclaim_block`, `msc_abort_unobserved_transfer`, `xhci_halt_and_reset` | failure preserves possible device writes and forbids recovery | controller-specific failure codes -- irrelevant to `NoCpuAccessWhileDeviceMayWrite`: every failed reset leaves authority with the device | `588ef83a5adf` |
| `Disabled` | `gem_tx_claim`, `net_rx_send_reply`, `net_transmit_ready`, `virtio_blk_submit`, `disk_status` | later requests are refused while Device authority remains stored; GEM also refuses after a confirmed halt, with CPU authority stored | error reporting -- irrelevant to `NoCpuAccessWhileDeviceMayWrite`: it does not touch the allocation | `8c014e661ca3` |
| `Finish` | `gem_tx_finish`, `gem_tx_unconfirmed`, `virtio_blk_receive_settle_used`, `virtio_blk_receive_settle_reset`, `virtio_blk_request_settle`, `virtio_blk_data_settle`, `msc_cbw_send_once`, `msc_data_send_once`, `msc_csw_receive_once`, `msc_data_receive_once`, `xhci_receive_configuration` (the compiler accepts the RX and TX finish builtins only in the record's declaring file, issues 716 and 717; a TX finish has no cache work) | RX/TX finish returns CPU authority after completion or confirmed reset/halt; the unfixed variant also permits timeout | cache instructions -- irrelevant to `UniqueAuthority`: they do not create a token | `c4f34105bfd7` |
| `CpuAccess` | `gem_send_built`, `virtio_blk_submit_owned`, `virtio_blk_submit_header`, `virtio_blk_submit_write_data`, `msc_cbw_header`, `msc_cbw_set`, `disk_write_sectors`, `msc_csw_receive_attempt`, `msc_received_copy_full`, `xhci_configure` | one CPU read or write through the protected allocation, permitted only with CPU authority | alias syntax and provenance -- irrelevant to `UniqueAuthority`: they cannot create another token, while their access safety requires the separate compiler checks; `xhci_dcbaa_publish` -- irrelevant to `UniqueAuthority`: the separately guarded session table update creates no fixed allocation token | `75204c248035` |

`UniqueAuthority` checks that the only token is either in the slot or held by
the request, including a retained Device token after reset failure.
`NoCpuAccessWhileDeviceMayWrite` retains its original name but covers device
reads as well as writes. `NoPrematureCpuAuthority` excludes CPU authority
while device access remains possible. These are bounded model evidence.

The GEM policy variant sets `txDown` on absent completion before halt.
Confirmed halt allows a CPU token to be put back, failed halt retains Device,
and neither permits another buffer write or submission (`NoReuseAfterHalt`).
Three negative variants recover on timeout, recover on failed halt, or ignore
the down flag. Both descriptors share the same allocation and token; their
identities and ring alternation are irrelevant to `UniqueAuthority`: neither
provides independent buffer authority. A failed claim may take and replace the
CPU token under two guard holds, but permits no `CpuAccess` or `Submit`.
The finish-to-put step is separate from a new claim, as in the driver.
`ObserveCompletion` cannot replace GEM's halt outcome after its wait expired.
The caller serializes network capability access as described in
`kernel/CONCURRENCY.md`; interrupt observations do not mint another token.
This model does not prove the compiler's direct/alias access rule, cache
maintenance, or the hardware reset contract; those require separate evidence.
Cache visibility of a receive handoff is DmaCacheVisibility.tla's (#625).

## ConsoleTx.tla -- terminal output from any CPU onto one queue (#663)

One process writes three chunks to the terminal and may run on core 0 or on a
peer between writes. The model is the design decision for GitHub issue #663
before any of it is built, so it describes the kernel as it stands
(`LOCKED = FALSE`) and the option chosen (`LOCKED = TRUE`) side by side.

`LOCKED = TRUE`: every CPU appends to the one transmit queue in a critical
section under one console lock, the transmit interrupt takes chunks out under
the same lock, and the lock order is run -> console. Each action is one such
critical section, so the queue order is the lock order and a writer's chunks
reach the wire in the order it wrote them. `LOCKED = FALSE`: core 0 appends
directly and a peer publishes to its ring, which core 0 moves into the queue
at moments of its own. Three variants each re-introduce one defect, and `make
modelcheck` requires each to fail:

- `LOCKED = FALSE` is the current design. A chunk written on a peer sits in
  the ring while a chunk written later on core 0 goes straight to the queue,
  so the wire gets them reversed. TLC and Apalache both report
  `ProgramOrder`. This is what garbled the echo on the board.
- `RECHECK = FALSE` is #550's decide-then-sleep window applied to the queue:
  the writer decides the queue is full in one critical section and publishes
  itself asleep in a later one, the interrupt drains between them, and the
  writer sleeps beside a queue with room. TLC and Apalache both report
  `NoLostWakeup`.
- `NESTED = TRUE` is the lock-order defect: the transmit interrupt keeps the
  console lock while it takes the run lock for the wake. A writer that got
  the run lock first wants the console lock, so each waits for the other. TLC
  reports `Deadlock reached`; Apalache only shows that the variant runs.
- `POLLWAKE = FALSE` is GitHub issue #1211: a drain outside the transmit
  interrupt (`PollDrain`: the RX handler's resume drain, a kernel log line's
  drain) makes the room a sleeping writer waits for, but only the interrupt
  path wakes writers, and with the queue empty nothing enables the interrupt
  again. The writer sleeps beside an empty queue. TLC and Apalache both report
  `NoLostWakeup`. The kernel's drain marks the wake owed and keeps the
  interrupt enabled until its service has run (`POLLWAKE = TRUE`).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `WriterEnter` | `syscall_write_segment_with` | a terminal write is admitted whole under the run lock | fd lookup and the user-memory copy -- irrelevant to `ProgramOrder`: they run before the chunk is admitted and change no queue or lock | `dd117e892f44` |
| `WriterAppend` | `uart_user_write`, `uart_terminal_write_chunk`, `uart_user_write_locked`, `uart_user_write_room_locked`, `syscall_write_segment_with`, `kernel_log_emit_line`, `kernel_log_emit_byte_locked`, `console_lock`, `console_unlock`, `mutex_acquire_measured` | the append to the queue under the console lock, or the decision that there is no room; on every CPU the same queue, and the run lock let go | short counts and partial chunks -- irrelevant to `ProgramOrder`: a partial chunk is a shorter chunk, and the model already appends each whole; nonterminal fd paths -- irrelevant to `ProgramOrder`: they do not append terminal bytes; kernel log lines -- irrelevant to `ProgramOrder`: they share the FIFO order without changing a terminal writer's chunk order; measurement counters -- irrelevant to `ProgramOrder`: they are updated under the same lock and never select queue contents, admission or ownership | `41af090acfe5` |
| `BlockWriter` | `kernel_process_block_uart_tx` | the writer publishes itself asleep under the run lock; `RECHECK` is the room re-check there | successor choice and the switch -- modelled elsewhere: `Wait4Block.Wait4Block` | `d28cda46e101` |
| `TxTake` | `uart_tx_service`, `uart_tx_drain_into_fifo` | one chunk leaves the queue onto the wire under the console lock and makes room; `NESTED` keeps the lock | the FIFO's capacity and the byte-by-byte drain -- irrelevant to `ProgramOrder`: bytes leave the queue in order, so a chunk taken whole is the same order | `23c3fa5b6f4b` |
| `PollDrain` | `uart_tx_drain_into_fifo_force`, `uart_terminal_resume_output`, `uart_wire_byte`, `kernel_log_tx_writer_room_locked` | a drain outside the transmit interrupt takes a chunk onto the wire under the console lock and, when it gives writers their room, keeps the interrupt enabled so the service runs the wake | the FIFO and the interrupt's own timing -- irrelevant to `NoLostWakeup`: an enabled TX interrupt is taken once the FIFO falls to its level, which the drained bytes guarantee; the echo queue -- irrelevant to `NoLostWakeup`: echo pending is one more reason the room predicate is false, and the drain that empties it is this action | `344bdb8cc930` |
| `TxWake` | `kernel_process_uart_tx_wake_all` | under the run lock, a writer asleep on room becomes runnable | which other processes wait on UartTx -- irrelevant to `NoLostWakeup`: the model has one writer, and each waiter is woken by the same scan; who polls for room -- modelled elsewhere: `WaitQueue.Walk` | `c2e2ab0ea925` |
| `Drain` | Retired terminal ring; negative variant only | the former route delays peer chunks independently of the shared queue | the retired implementation -- irrelevant to `ProgramOrder`: this action is reachable only in the unfixed variant and remains its negative control | `e3b0c44298fc` |
| `Migrate` | `kernel_process_timer_schedule` | the process changes CPU between writes, never inside one while `KERNEL_PREEMPTIBLE` is 0; with `PREEMPTIBLE` (the #638 flip) also between a write's decision and its sleep, and the `preemptible` variant passes | affinity -- irrelevant to `ProgramOrder`: it only forbids some moves, and the model already allows each one it forbids | `5c75218ce2f9` |

Where the kernel stands against the model: terminal writers on every CPU,
the shared queue and FIFO drain use the console lock, with order run -> console.
The TX interrupt (`uart_tx_service`) releases it before the wake. Writer-room
rechecks also take the console lock. The maintained terminal follows
`LOCKED = TRUE`, `RECHECK = TRUE`, `NESTED = FALSE`, `POLLWAKE = TRUE`. The terminal ring and
its DDB rendezvous are retired; `Drain` remains only in the unfixed model
variant to demonstrate the old reordering.
The retained kernel-log publication stream is separate from terminal ordering.

Properties:

- `ProgramOrder` (safety): the wire is in the order the process wrote.
- `NoLostWakeup` (safety): the writer is never asleep while the queue has
  room and no wake is on its way.
- `AllSent` (liveness, TLC only): every chunk is written and sent, under
  fairness on each action.
- `TypeOK`: bookkeeping sanity.

### Bounded input-flow and retained-work slice

`FLOW = TRUE` selects the input-flow slice. `FLOW = FALSE` keeps the original
writer/wake state machine: its actions, constants, fairness and properties
are unchanged under projection onto `writerVars`; the added variables have
one fixed initial state. The original fixed variant still explores 64 states.
The two slices do not multiply each other's state spaces.

The flow slice has two queue slots, three byte admissions, three alternating
STOP/START requests, one pause/resume cycle, one complete-stop cycle, and one
unrelated console holder. One additional publication is either echo or an
owed writer wake; the ordinary queue is present in all three auxiliary cases.
The queue's serial identities distinguish bytes older and newer than a
request, including a signal flush that removes an older terminal byte. FIFO
room and eventual level-IRQ delivery are external fairness assumptions, not
measured UART timing or a proof of the implementation.

Publication and retirement are split into phases while their real console
guard remains held. Ordinary actions cannot enter those phases. A complete
stop may interrupt them and reads only atomic hints: it does not make guarded
fields a coherent snapshot. A stopped producer finishes its normal kick; a
consumer with a retired byte finishes its one FIFO store after resume. Peer
pause-word publication and its later console-mask update are separate actions,
as are unpause publication and the console drain/kick.

Variants:

- `flowfixed` checks ordering, coalescing, partial publication/retirement,
  peer pause, complete-stop resume and terminal ownership. The focused run
  explored 1,233,936 states, depth 36, in 170 seconds with one TLC worker and
  a 2 GiB heap; this is a component measurement, not the whole model lane.
- `flowstopdisabled`, `flowstartdisabled` and `flowbothdisabled` preserve
  disabled control bytes as acknowledgements without physical emission.
  `FlowNoDuplicate`'s alternating-byte check applies only when both controls
  are enabled: a disabled opposite control legitimately permits repeated
  physical STOP or START identities. The both-disabled variant has no
  physical control-take/clear/store action, with that reason on the coverage
  list. Queue and auxiliary service remain reachable.
- `flownokick`, `flownorearm` and `flowpauseoff` lose `FlowNoStranded`;
  `flownofence` loses `FlowNoOvertake`; `flownocompact` loses `FlowFenceExact`;
  `flowlatehint` loses `FlowHintCoversPending`; `flowbadowner` loses
  `FlowTerminalQuiet`.
- `flowhintonly` retains flow-hint rearm but omits ordinary queue, echo and
  owed-wake hints. Its sole liveness property, `FlowQuiesces`, fails: DDB can
  stop a holder or a consumer after the flow hint cleared, leaving retained
  work with TXIM off and no future producer kick. This models the missing
  retained-work rearm, not a claim that a kernel race was observed. The
  original writer/wake and console-owner controls remain separate.

`FlowLatest` and `FlowQuiesces` are bounded liveness evidence under the stated
fairness. Terminal ownership ends ordinary-progress obligations. A zero
configured byte updates the acknowledged state without a NUL or a pending
physical control. Accepted column/wire-last prediction is checked by the
real boot API probe, not confused with this model's physical wire sequence.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `FlowAppend` | `kernel_log_tx_push`, `uart_user_write_locked` | an ordinary byte is admitted under the console guard, in queue order, with its terminal tag | whole user chunks -- modelled elsewhere: `ConsoleTx.WriterAppend`; the byte's numeric value -- irrelevant to `FlowNoOvertake`: serial admission identities decide its position | `364231974eea` |
| `FlowBegin`, `FlowPublish`, `FlowKick` | `kernel_log_terminal_flow_request` | a request retains the console guard across hint publication, guarded desired/pending state, coalescing and the IRQ kick | column/wire prediction and configured nonzero byte values -- irrelevant to `FlowNoStranded`: they change neither pending state nor service (the real boot probe covers their API behavior); unrelated guarded stores between hint phases -- irrelevant to `FlowHintCoversPending`: the stopped observer reads only the atomic hint, and the producer finishes before releasing its guard | `3383cabfb5cb` |
| `FlowTake`, `FlowClearHint` | `kernel_log_tx_flow_take` | the real guard transfers one ready control to a consumer local, retires pending, then clears its hint; a peer pause permits the independent control ahead of paused data | normal metadata stores within a phase -- irrelevant to `FlowHintCoversPending`: no ordinary actor can acquire the retained guard and the complete-stop observer reads only the hint | `542ed13f91ce` |
| `FlowStore` | `uart_tx_drain_into_fifo_mode`, `uart_tx_store` | the same guarded consumer performs the one FIFO store, including after a stop/resume | physical FIFO readiness across a complete stop -- modelled elsewhere: `ConsoleRoom.Release`; eventual physical room -- irrelevant to `FlowNoDuplicate`: delaying a store cannot duplicate a control, and hardware progress is a stated liveness assumption | `93a5214345fa` |
| `FlowDrain` | `kernel_log_tx_pop`, `uart_tx_drain_into_fifo_mode` | older queued bytes retire in order and decrement the pending control's preceding-byte count; a stopped force drain requires a real try-guard | writer wake details -- modelled elsewhere: `ConsoleTx.TxWake`; FIFO capacity -- irrelevant to `FlowNoOvertake`: capacity delays stores without changing their order | `40ff98404afc` |
| `FlowFlush` | `uart_terminal_flush_output`, `kernel_log_tx_keep_kernel_bytes` | signal flush keeps kernel bytes and recomputes how many surviving bytes precede the control | echo expansion -- irrelevant to `FlowFenceExact`: flow already has priority over the separate echo queue; interrupted compaction stores -- irrelevant to `FlowHintCoversPending`: a stopped observer never reads that guarded snapshot | `7cdea47f1fbe` |
| `FlowPauseState`, `FlowResumeState` | `terminal_input_decode` | atomic pause/unpause publication under the process-run guard, before the later console operation | terminal decoding other than START/STOP -- irrelevant to `FlowNoStranded`: those outcomes do not publish this pause word | `4475cf4d679e` |
| `FlowPause` | `uart_terminal_stop_output` | a separate console critical section keeps the flow IRQ enabled despite paused ordinary output | which CPU publishes pause -- irrelevant to `FlowNoStranded`: every CPU uses the same console guard and atomic pause word | `620d81cea616` |
| `FlowResume` | `uart_terminal_resume_output` | the later console critical section drains/kicks resumed output | the input reader's process-run wake -- modelled elsewhere: `ConsoleTx.TxWake` | `86e1bf92fd70` |
| `FlowQuiesce` | `uart_tx_service` | a TX service masks its source only when no independent flow remains and ordinary data is absent or paused | the actual run-lock wake -- modelled elsewhere: `ConsoleTx.TxWake` | `0d053cc05408` |
| `FlowHold`, `FlowReleaseHold` | `uart_terminal_column`, `console_lock`, `console_unlock` | an unrelated holder may be stopped after publication and resume without an append or implicit output kick | the returned column value -- irrelevant to `FlowQuiesces`: this holder changes no queued work | `7639d5a2f4fd` |
| `FlowStop` | `kernel_log_tx_stand_down_stopped`, `uart_tx_flush_stopped` | complete stop can find a retained console guard, so Busy leaves queued work and disables TXIM | world-stop acquisition -- modelled elsewhere: `WorldStop.Read`; successful try-lock force drain -- modelled elsewhere: `ConsoleTx.FlowDrain` | `ecfc88a2415f` |
| `FlowContinue` | `kernel_log_tx_resume` | exact live-owner restoration under the existing complete-stop borrow rearms flow, unpaused queued/echo data or owed wake from atomic hints | priority and owner identity -- modelled elsewhere: `ConsoleOwner.Resume`; partially published guarded state -- irrelevant to `FlowQuiesces`: hints are atomic and a pre-publication producer finishes its ordinary kick after resume | `3e5fa2859ca7` |
| `FlowTerminal` | `kernel_log_tx_take_owner`, `kernel_log_tx_resume` | sticky terminal ownership prevents IRQ rearm and ends ordinary progress obligations | console priority arbitration -- modelled elsewhere: `ConsoleOwner.Terminal` | `5c776b59b79d` |
| `FlowOfferAux` | `terminal_echo_push`, `uart_tx_drain_into_fifo_mode` | one echo or owed-wake publication has an ordinary producer kick, and may then be retained across a complete stop | simultaneous extra auxiliary work -- irrelevant to `FlowQuiesces`: the resume predicate ORs the hints, so another positive hint only enables service (the model tests each auxiliary kind with the normal queue present) | `1ea5ea6fa871` |
| `FlowDrainEcho` | `terminal_echo_read`, `uart_tx_drain_into_fifo_mode` | echo drains after the normal queue and remains paused except for a complete-stop force drain | echo's byte expansion -- irrelevant to `FlowQuiesces`: each pending expansion is more work behind the same atomic pending hint | `a8fb6cd3461f` |
| `FlowWakeService` | `uart_tx_service` | TX service retires the owed-wake hint, and its caller can run the wake after releasing the console guard | the sleeping-writer scan -- modelled elsewhere: `ConsoleTx.TxWake` | `0d053cc05408` |

## ConsoleRoom.tla -- FIFO room across a returning debugger stop or refusal

A console-guard holder has checked one free FIFO slot and can be stopped
before its one unchecked DR store. DDB's last polled byte can fill that slot.
The fixed return waits for one free slot after its final byte and before
releasing the machine. Every normal checked store, including the scalar
spinning path, holds the existing console guard across check and store.
Thus only one stopped checked writer can resume ahead of another guard
holder. The device can only remove bytes in that interval.

The bounded slice has two slots, initially one occupied, one checked guarded
writer, one possible legacy unguarded writer, at most one complete DDB
cycle, and at most one refusal.
This is a feasible mid-section snapshot representing one remaining free
slot, not a claim that the PL011 has only two slots or a core-count shortcut.
Normal stores in this selected scenario occur after a complete return or
a refusal. A refusal tries the console lock once: a held lock routes the
report to the diagnostic ring without writing the FIFO, and a free lock
serializes the polled UART output with ordinary writers. The unguarded
refusal control can consume the checked slot before the holder stores.
The two partial fixes each fail `NoFullStore`: omitting the return fence
invalidates the held observation, while a fence without normal serialization
lets another unchecked writer consume the slot first. The `old` variant
also omits the refusal guard and fails. All five variants use Apalache length 8.
The fixed run reports every action; there is no dead-action allowance.

This is bounded safety evidence for the complete, nonterminal return and
Busy/Partial refusal. It does not model terminal crash reporters, actual
ring retention, or the stop acquisition protocol. Returning
from the room poll relies on the same autonomous hardware progress as each
existing polled debugger byte; no deadline or whole-FIFO-empty condition is
added. Priority and sticky terminal ownership remain ConsoleOwner's concern.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Init` | `uart_tx_drain_into_fifo_mode`, `uart_tx_spin_store_locked` | a real guard holder has observed room and retains one checked store | queue/control/echo bookkeeping -- modelled elsewhere: `ConsoleTx.FlowTake`; earlier device history -- irrelevant to `NoFullStore`: the snapshot has one free slot, and device progress only removes bytes | `73adeeb3004c` |
| `RawCheck` | `uart_tx_spin_store` | the fixed scalar writer acquires its existing guard before its FIFO check; the old variant checks without it | prior column bookkeeping -- irrelevant to `NoFullStore`: it has finished before this snapshot and makes no DR store | `df9c1541ea9d` |
| `NormalStore` | `uart_tx_store`, `uart_tx_drain_into_fifo_mode`, `uart_tx_spin_store_locked` | the retained checked writer makes one DR store while holding the guard | later guarded bookkeeping and release -- irrelevant to `NoFullStore`: collapsing release earlier only enables another fresh guarded check, and the bookkeeping makes no unchecked write | `08feb5435ad5` |
| `RawStore` | `uart_tx_spin_store`, `uart_tx_store` | the scalar checked store shares exclusion with the normal writer only in the fixed variant | wire-last accounting -- irrelevant to `NoFullStore`: it happens after the physical store and cannot repair or invalidate that store's room | `3d42d8cc2b37` |
| `Stop` | `kernel_ddb_enter`, `kernel_log_tx_stand_down_stopped` | the complete stop freezes a console holder and its local checked byte; the held lock prevents the entry flush | incomplete acquisition -- irrelevant to `NoFullStore`: refusal has no authority to stop a checked writer; refusal without the guard -- modelled elsewhere: `ConsoleRoom.RefusalRetain`; refusal with the guard -- modelled elsewhere: `ConsoleRoom.RefusalWrite`; owner priorities -- modelled elsewhere: `ConsoleOwner.EnterDdb` | `23182a20ec8b` |
| `LastDebugByte` | `ddb_puts`, `uart_debug_putc` | the last debugger byte waits for room before writing, and can consume the final free slot | earlier debugger text -- irrelevant to `NoFullStore`: only occupancy after the final byte determines the returning holder's room | `002a9c9a449e` |
| `Release` | `kernel_log_tx_resume_room`, `kernel_ddb_enter_stopped`, `kernel_ddb_enter` | the existing complete-stop borrow keeps peers excluded until the final one-room fence returns; intervening restore operations do not write the UART | queue rearm -- modelled elsewhere: `ConsoleTx.FlowContinue`; terminal ownership -- modelled elsewhere: `ConsoleOwner.Resume`; command echo -- irrelevant to `NoFullStore`: it uses the stopped polling path before the final room fence | `57a86062fb87` |
| `RefusalRetain` | `ddb_report_stop_refusal`, `console_try_lock`, `diagnostic_trace_record` | a failed try emits no FIFO byte; the IRQ-safe record receives the refusal | ring payload and overwrite -- irrelevant to `NoFullStore`: the ring makes no UART access | `726a4ad46ed2` |
| `RefusalWrite` | `ddb_report_stop_refusal`, `console_try_lock`, `ddb_puts`, `uart_debug_putc`, `console_try_unlock` | successful try holds the guard through the polled store and release; the old refusal can write with a checked peer | earlier refusal text and device drains -- irrelevant to `NoFullStore`: ordinary checks are excluded until the last store releases the guard, and the device only removes bytes | `b8c5feb7aa0f` |
| `DeviceDrain` | `uart_tx_fifo_full`, `uart_init` | autonomous enabled TX removes a FIFO byte without a kernel guard, as observed through TXFF | baud and physical timing -- irrelevant to `NoFullStore`: delaying removal cannot turn a free slot into a full one, while eventual removal is a separate trusted liveness premise | `96cafe0833f3` |
| `Done` | No kernel operation; a quiescent stutter | both selected checked stores are past their physical write | later ordinary requests -- irrelevant to `NoFullStore`: this bounded slice covers one in-flight pair and one debugger cycle | `e3b0c44298fc` |

## OrphanReap.tla -- who collects a zombie its parent cannot (#1310)

A child and its parent exit independently, on different CPUs. A zombie is
reapable only once the CPU that ran its exit has left its stack, so a parent
exiting before that release cannot collect it, and nothing waits for it
afterwards. Two checks under the run lock cannot both miss: the hold that
makes the parent Exited has just found no reapable zombie, and the hold that
releases the child's stack asks whether the parent is still Running.
`NoStranded` says no reapable zombie sits with a parent past Running and no
CPU having taken it on; `Collected` says every child ends up reaped.

Three variants: `fixed`; `separatehold`, the drain's last search in a hold of
its own, a window before the exit; `leaveblind`, the release asking nothing.
Each of the last two loses `NoStranded`.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `ChildExit` | `kernel_process_child_exit` | the child becomes a zombie and its CPU stands on its stack | the rest of exit -- modelled elsewhere: `StackOwnership.ChildExit` | `7de176229276` |
| `ChildLeave` | `kernel_process_orphan_defer`, `kernel_process_stack_idle_complete` | the hold that releases the stack asks after the parent, and takes the reap on when it is past Running | the other release, at a switch to a successor -- irrelevant to `NoStranded`: `kernel_process_stack_switch_take` makes the same call in the same hold | `ff54361d6e62` |
| `DeferredReap` | `kernel_process_reap_zombie` | the releasing CPU reaps | the two-reaper race -- modelled elsewhere: `RecordLifetime.SecondReaperTake` | `3d22a6bffa70` |
| `ParentDrainReap`, `ParentExitDrained` | `kernel_process_exit_lock_drained`, `kernel_process_first_zombie_of` | a found zombie is reaped; a hold that finds none is the one the parent becomes Exited in | the reap's two holds -- irrelevant to `NoStranded`: the zombie is on no other path once found, and a second reaper is the race above | `354f2671d12e` |
| `ParentReaped` | `kernel_process_reap_zombie` | the parent's own parent reaps it, and the hold that takes it marks the child orphaned | the wait that led there -- irrelevant to `NoStranded`: only that the parent can go away matters | `3d22a6bffa70` |

## ParentLink.tla -- the parent state a process reads with no lock (#2935)

A process asks with no lock whether it has a parent, or had one, while another
CPU reaps that parent. PID 1 alone answers that it has none, and an exiting
process that answered it took PID 1's exit (#2181). The state is one word of
three values, and a reap moves it from Linked to Orphaned with one store.
`ChildNeverRoot` says no child ever reads Root.

Two variants: `fixed`; `split`, a reap that stores Root and then Orphaned, as
the two words `has_parent` and `orphaned` showed a reader. It loses
`ChildNeverRoot`.

The model is small on purpose. What it adds to reading the code is the state
table below: the build refuses a function that stores the word and is not
listed, and a step that stores it twice.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Publish` | `kernel_process_clone_begin` | the hold that publishes a child stores Linked before it runs | the rest of clone -- irrelevant to `ChildNeverRoot`: it stores no parent state | `e2181b5223d1` |
| `Read` | `kernel_process_is_child` | one load of the word, no lock | the current-process read before it -- irrelevant to `ChildNeverRoot`: it reads no parent state | `b46e49235511` |
| `Orphan` | `kernel_process_orphan_children`, `kernel_process_clone_context_install` | one store of Orphaned: the reap of the parent, and a thread, which nobody waits for | the walk of the child list -- irrelevant to `ChildNeverRoot`: each record has its own word | `c195e13805fc` |
| `Leave` | `kernel_process_reap_claim`, `kernel_process_clone_rollback` | a record that goes away stops being Linked, under the run lock; an orphan stays one | the teardown -- irrelevant to `ChildNeverRoot`: the process does not run any more | `ae815a8b5992` |

The kernel state behind the model, checked against the compiled kernels
(`docs/MODEL_STATE_CHECK.md`, #2141):

| Variable | Kernel state | Changed in |
| --- | --- | --- |
| `link` | `ProcessFamilyFlags.parent_state` | one atomic operation |
| `life` | none: the model's own account of the child | - |
| `halfway` | none: only the control reap has it | - |
| `seen` | none: the caller's own answer, and no stored word | - |

| Writes with no action | Variables | Why it needs none | Reviewed |
| --- | --- | --- | --- |
| `process_pool_alloc_held` | `link` | irrelevant to `ChildNeverRoot`: it zeroes a new slot that nothing names yet, before `Init` of that process | `da048b612439` |
| `scheduled_process_record_reset` | `link` | irrelevant to `ChildNeverRoot`: it resets the record of a process that does not run any more, before the record is removed | `0bd96ad15f2d` |
| `scheduled_process_slot_remove` | `link` | irrelevant to `ChildNeverRoot`: it zeroes and frees the record of a process that does not run any more | `6c30dccc3cbc` |
| `scheduled_process_retired_stack_take` | `link` | irrelevant to `ChildNeverRoot`: it zeroes the record that only held a listed stack (#2738), which stands for no process of the model | `a866319df330` |

## ConsoleOwner.tla -- console ownership by priority, any core (#830)

The switch between the queued console and the spinning one, after the UART
interrupt (and with it the queue's drain) stopped being core 0's. Maintainer
decision 2026-10-23, option C, modeled on Linux's nbcon: one atomic word in
`kernel/printk/log.tkb` holds an owner priority and cpu and a TERMINAL bit,
and the queue is live only while the platform has armed it and the word is
zero. Emergency (1), DDB (2) and the crash console (3) take the word by
compare-swap over a strictly lower priority, from any core; the two that
never return set TERMINAL even when outranked, and DDB gives back what it
displaced only while its own owner field is still there. Two cores, each
of which may enter DDB, continue, or enter a terminal path.

- `BLIND = TRUE` is the resume the kernel had before: it stores the found
  state back unconditionally. A DDB that continues after an emergency on the
  other core makes the queue live under it. TLC reports `TerminalStays`.
- `NOSTICKY = TRUE` is an outranked emergency that leaves no mark: the same
  continue, through a correct compare-swap, does the same. TLC reports
  `TerminalStays`.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Activate` | `kernel_log_tx_activate` | the platform arms the queue once | the boot probe's re-init (`kernel_log_tx_ownership_reset`) -- irrelevant to `TerminalStays`: it runs on core 0 before any other core or terminal path exists | `3ae1a435357f` |
| `EnterDdb` | `kernel_log_tx_stand_down_stopped`, `kernel_log_tx_take_owner`, `kernel_ddb_enter_stopped` | one compare-swap at debugger priority, or Outranked with no token | the queue flush after a successful take, a try-lock since #920 -- irrelevant to `TerminalStays`: it changes no ownership; the world stop -- irrelevant to `TerminalStays`: it only forbids some interleavings, and the model already allows each one it forbids; command echo -- irrelevant to `TerminalStays`: it writes UART bytes after the ownership take and changes no owner | `4cab40a1465b` |
| `Terminal` | `kernel_log_tx_stand_down`, `kernel_log_tx_stand_down_stopped`, `kernel_log_tx_take_owner`, `kernel_log_enter_emergency`, `crash_console_run` | a take at emergency or panic priority, or TERMINAL alone when outranked; the core never returns | the per-core emergency byte path -- irrelevant to `TerminalStays`: it makes that core spin and never reads the word; the bounded retry of a lost compare-swap -- irrelevant to `TerminalStays`: each attempt is this one action, and an exhausted retry leaves the word as some other terminal taker set it | `19c664865f40` |
| `Resume` | `kernel_log_tx_resume` | the compare-swap from DDB's own owner field back to the found owner, keeping TERMINAL; `BLIND` stores it unconditionally | the read-back line DDB prints -- irrelevant to `TerminalStays`: it only reads the word | `3e5fa2859ca7` |

## UartServe.tla -- the UART serve try-lock under 1-of-N delivery (#925)

#830 routes the UART SPI to every online core (GICv2 1-of-N), and one core
at a time serves it: `uart_irq_serve` takes `uart_irq_service_busy` by
compare-swap, and a core that finds it taken EOIs and leaves. That is safe
only because every PL011 source is level: what the server did not drain
keeps the line up, so the interrupt is pending again. Three cores, an RX
FIFO of two bytes, and three source events (RX bytes or TX-space) in all.
`NoStranded`: no RX byte or TX-space event waits with no core about to serve
it and nothing pending; `OneServer`; `Quiesces` (liveness, TLC only): once
the sources stop, everything is served.

- `fixed` drops GICv2's active-state gate (`GATE = FALSE`): the SPI may reach
  a second core while the first is inside the handler, as
  `uart_irq_affinity.tkb` conservatively assumes. This is the variant that
  contends the try-lock.
- `gated` keeps the gate. The kernel clears the busy word before its EOI,
  so under the gate the try-lock is never contended (`TryLockBusy` is
  allow-listed as dead): the try-lock is a defence for deliveries the gate
  does not cover, not a path QEMU's GIC takes.
- `edge` (`EDGE = TRUE`) latches the interrupt on a rising line and lets a
  delivery consume it. A byte arriving after the server's drain goes to a
  core that finds the service busy and leaves. TLC reports `NoStranded`.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Deliver` | `uart_irq_route`, `irq_line_route_any` | the GIC hands the pending SPI to any idle core of the route, which acknowledges it; `GATE` forbids it while the SPI is active | which cores are online and the route rewrite after each EOI -- irrelevant to `NoStranded`: a narrower route only forbids some deliveries, and pending stays a property of the source | `0b3ce099ee79` |
| `TryLockWin` | `uart_irq_serve` | the compare-swap of the busy word from 0 to 1 wins | the per-core taken counter -- irrelevant to `NoStranded`: it is only read by the boot report | `4d59fc9bac41` |
| `TryLockBusy` | `uart_irq_serve` | the compare-swap finds the word taken; the core goes to its EOI | nothing | `4d59fc9bac41` |
| `ServeTx` | `uart_irq_service`, `uart_tx_service` | the TX FIFO is refilled above its level | the writer wake under the run lock -- modelled elsewhere: `ConsoleTx.TxWake` | `5c2547f0b327` |
| `DrainRx` | `uart_irq_service`, `uart_rx_drain` | the RX FIFO is drained to RXFE | a BREAK that ends the drain early -- irrelevant to `NoStranded`: the bytes it leaves keep the line asserted, the same as bytes that arrive after the drain | `4403d9f64666` |
| `Release` | `uart_irq_serve` | the busy word is stored back to 0 | nothing | `4d59fc9bac41` |
| `Eoi` | `rp1_vector_iack`, `uart_irq_after_eoi` | the SPI stops being active on this core | DDB entry after the EOI -- irrelevant to `NoStranded`: the core takes no further UART step, which the model already allows by never delivering to it | `a9945145c1a8` |

## WorldStop.tla -- CPU startup and a complete machine stop

A shared nonblocking gate serializes CPU_ON reservations and stop requests.
Before firmware can expose a CPU, its bit joins the possible-participant set.
Only definitive absence removes a new bit. A complete machine stop captures
this set under the gate and waits for current-generation acknowledgements
from every other participant, including pending and uncertain starts.

The fixed model has three CPUs and two non-reused generations. TLC checks its
whole finite state graph; Apalache checks safety through eight steps. The
`subset` variant accepts a caller-selected subset as full-machine authority;
the `ungatedstart` variant starts a CPU during inspection. Both must violate
`NoUnstoppedRead` (the latter's Apalache bound is ten).

`RequestResolves` checks only that a waiting request eventually completes or
times out, under weak fairness on those two actions. It does not guarantee
that retries ever obtain a complete stop. IRQs opening infinitely often and
weak fairness alone do not guarantee that every CPU acknowledges within one
bounded wait or that an initiator wins a contested gate. No starvation-freedom
claim follows from this model alone; `WorldStopRetry.tla` checks the retry's
liveness under the timing and fairness assumptions it states. Physical
holding, firmware status truthfulness,
ARM ordering, interrupt decoding and raw mint correctness remain trusted.
The model treats owner-side reads as indivisible and does not model owner IRQ
mutation. The implementation now saves and masks owner IRQs before claiming
the gate, retaining that exclusion in full/partial stop and CPU-start guards.
Compiler tests reject IRQ re-enablement while those guards or derived pool
views remain live; this is separate evidence from the bounded model.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `StartReserve` | `cpu_start_reserve` | claim before adding the possible target, sharing the stop gate | exact bit encoding, and the gate's distinct start-holder value (#556) -- irrelevant to `NoUnstoppedRead`: the set is the mask's membership relation, and the value only names which holder a refused claim met | `221cea4bd519` |
| `StartFirmware`, `CpuArrive` | `qemu_psci_cpu_on`, `rpi5_psci_cpu_on`, `kernel_secondary_main` | reserved target can execute before or after the firmware call returns | entry assembly and PSCI encoding -- irrelevant to `NoUnstoppedRead`: a CPU may arrive at any step after reservation; the cache-geometry halt before arrival (#759) and the FEAT_PAN halt after it (#1032) -- irrelevant to `NoUnstoppedRead`: each reads no shared state and is a CPU that never arrives | `83569268474a` |
| `StartFinish`, `StartAbsent` | `cpu_start_finish`, `cpu_start_gate_release` | uncertain targets stay possible; only definitive absence removes a new reservation before releasing the gate | scheduler's contiguous online prefix -- irrelevant to `NoUnstoppedRead`: the full stop uses the independent possible-participant mask | `3b9c33103850` |
| `Claim`, `Publish` | `world_stop_claim`, `world_stop_begin_claimed`, `world_stop_machine_begin`, `world_stop_machine_begin_holding_probe` | one initiator; set capture under the gate; fresh request generation | the whole-machine stop's bounded wait while a start reservation holds the gate, including a release right after a failed CAS, which is classified by the value that CAS observed (#556, #613) -- irrelevant to `NoUnstoppedRead`: it changes no state until the gate is free and then takes the same `Claim`, or answers Busy; generation exhaustion -- irrelevant to `NoUnstoppedRead`: two generations are never reused and exhaustion only refuses another request; subset probe API -- irrelevant to `NoUnstoppedRead`: its distinct WorldStopped type cannot enter a whole-machine reader | `82296c4c6854` |
| `Ack`, `PenExit`, `ToggleIrq` | `world_stop_hold`, `kernel_world_stop_serve`, `kernel_ddb_stopped_root_publish`, `kernel_ddb_stopped_root_retire` | ack current request only after entering the pen; exit only when request changes; masked IRQs can delay ack (the quiescent SGI; the debug stop's NMI-priority SGI is taken through the priority mask, #920) | physical instruction timing -- irrelevant to `NoUnstoppedRead`: arbitrary scheduling allows every delay; stopped-root sequence parity -- irrelevant to `NoUnstoppedRead`: capture precedes ack and does not change stop state, and an unsettled root is refused | `9a2606d6ad3f` |
| `Complete`, `Timeout` | `world_stop_begin_claimed` | all captured targets must ack the current generation; timeout yields no complete authority | spin count -- irrelevant to `NoUnstoppedRead`: timeout may happen at any waiting step | `49a9c362c47c` |
| `Release` | `world_stop_resume`, `machine_stop_release`, `machine_stop_partial_release` | end the local authority before clearing request and releasing claim, then restore saved initiator IRQs | terminal keep-forever -- irrelevant to `NoUnstoppedRead`: it never resumes or releases the gate | `cc51d1aca6ff` |
| `Read` | `kernel_process_ddb_copy`, `kernel_ddb_enter_stopped`, `ddb_render_events`, `diagnostic_trace_copy_cpu`, `process_record_inspect_stopped`, `scheduled_process_record_stopped`, `scheduled_process_slot_remove`, `address_space_inspect_stopped`, `fd_context_inspect_stopped`, `fd_block_inspect_stopped`, `kernel_fd_table_stopped_entry`, `process_image_inspect_stopped`, `scheduled_process_diagnostic_copy`, `crash_snapshot_shared_stopped`, `address_space_diagnostic_snapshot_translate`, `crash_console_dispatch_stopped`, `kernel_net_rx_frame_pending` | inspection, including event copies, requires the borrowed machine authority; scoped pool loans cannot cross resume or slot destruction | pool metadata Busy/Stale refusals and which record fields and memory commands are inspected -- irrelevant to `NoUnstoppedRead`: every successful inspection is gated by the same machine authority, while metadata consistency is a separate trusted mint condition checked before inspection; command echo -- irrelevant to `NoUnstoppedRead`: it writes only accepted bytes and holds the same complete stop | `4d01dfedb3bd` |

## Keeping models and the kernel in step

A model and the `.tkb` code drift apart silently: nothing compiles them
together. Three things keep them in step:

1. **The table above.** Each action names the functions it abstracts and
   what it deliberately leaves out. A reviewer of a change to one of those
   functions reads the row and asks whether the model's claim still holds.
2. **A build check that the named functions exist and every drop is
   justified** (in place). It catches a rename, a removal and a path left
   out with no reason, not a change of behaviour.
3. **A review stamp per row** (in place). The Reviewed column is a hash of
   the compiler's `body_hash` (docs/CALL_GRAPH.md) of every definition, in
   either kernel, of the functions the row maps and of the guards its
   dropped paths name. Any token change to that code fails the kernel build
   until someone re-reads the row against the model and runs
   `make model-map-restamp`; the commit that restamps says what was
   reviewed. A comment-only edit keeps the stamp. The restamp also
   writes `function_map_digests.tsv`, so a stale row names each function
   whose digest moved, old and new (#1029). The
   stamp says only "look again", not what is wrong, and it fires whether or
   not any test exercises the change.
4. **Writers and steps, for a model with a state table** (LogRing,
   StackOwnership, ThreadGroupExit, TickWake and Wait4Block, #2141). The build compares the table with what every compiled
   function writes: a function that writes the state and is in no table
   fails, and so does a step that writes in two lock holds.
   docs/MODEL_STATE_CHECK.md has the rules and their limits.

## AsidRollover.tla -- address-space numbers across a rollover (#2458, #2373)

A rollover flushes every TLB and starts to give the ASIDs out again while the
other cores go on running under theirs, and their TLBs fill again at once.
One hold of the ASID lock takes a number, records it as the one the core runs
under and writes the root register. A rollover in that hold copies the
records, and the new generation passes over the copied numbers (#1738).
The threads of a process run one space on several cores, and a TLBI for it
names the one number written down for it. So a space that a core ran at the
rollover keeps its number, whichever core installs it next.

Two cores, four address spaces, three numbers, and both cores may run one
space. The hardware may translate at
any time, so a core has an entry for its root from the install on and right
after every flush. `Safety` is `OwnTranslations` (a core never uses an entry
that another address space left), `OwnNumbers` (two cores never run two
address spaces under one number), `OneNumber` (every entry of a space is under
the number written down for it, so a TLBI misses none) and `NoStop` (no switch
gives the kernel up).

- `fixed` holds `Safety` over three generations; `ends` holds it over two and
  `SwitchEnds`: every switch ends, with no other core taking a step for it.
- `nokeep`: running cores' numbers are given out again, the kernel before
  #1738; violates `OwnNumbers`, and `OneNumber` before it.
- `livekeep`: the record is read at each assignment and not copied; a core
  that left its number after the flush leaves its entries behind; violates
  `OwnTranslations`.
- `atprepare`: the number is taken before the commit, and a commit that finds
  it void stops the kernel, as an exit did (#1737, #2026); violates `NoStop`.
- `twoholds`: the number is taken in one hold and installed in another;
  violates `OwnTranslations`.
- `newnumber`: a space whose number is of an old generation gets a new one,
  although another core still runs it under the old, the kernel when threads
  came (#2373); violates `OneNumber`.
- `readbefore`: the stamp is read before the hold, so two cores that install
  one space both find it old; violates `OneNumber`.

The other faulty variants run each space on one core only.

Left out: the barriers of the flush and of the register write, and the
hardware's own rules for both; how a record names its space, which here is the
space itself and in the kernel its number with its root's L1 page. `CommitChecked`,
`Choose`, `InstallChosen`, `ReadStamp` and `CommitRead` exist only in the
faulty variants.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Prepare` | `address_space_prepare_held` | the process is reserved for this core and nothing is taken yet | the liveness of the root -- irrelevant to `OwnTranslations`: a root that is not live is refused before anything is taken | `978e4e608f34` |
| `Commit` | `address_space_commit_held`, `address_space_install_here`, `asid_install_begin`, `asid_install_choose`, `asid_install_end`, `asid_assign_locked`, `asid_rollover`, `asid_is_kept`, `asid_is_kept_for` | the read of the space's number and stamp, the compare, the assignment with its rollover, the record, the register write and the write of the number and stamp are one hold | the TLBI's own read of the number, which takes no lock -- irrelevant to `OneNumber`: the number of a space that a core runs does not change | `3db8592f6459` |
| `Leave` | `address_space_activate_held` | the kernel's root is installed and the record stays | that the kernel's root has a number of its own -- irrelevant to `OwnNumbers`: number 1 is never given out | `2d5d8e7f8247` |

## SharedAddressSpace.tla -- two threads on one page (#2372)

The threads of a process run on several cores with one address space. Each
may touch a page, write it, unmap it and map it again at any time, and a user
access takes no lock: it goes by the TLB of its core. The maps lock covers
the table of maps and the descriptors, for one hold at a time.

One page, two threads, three frames. The page starts copy-on-write, its frame
shared with another address space. What a touch maps is prepared before the
lock is taken, as a file's page is; an anonymous page is prepared under it,
which is the same with fewer interleavings. `Safety` is `TlbOk` (no TLB names a
free frame), `MappedOk` (no descriptor without a map), `LastWriteOk` (the page
holds the last write) and `NoLeak` (every frame's users are counted).

- `fixed` holds `Safety`.
- `nolock`: the same steps without the lock. A copy-on-write copy replaces a
  page the other thread has written since; violates `LastWriteOk`.
- `norecheck`: the page a touch prepared is installed without a second look;
  violates `MappedOk`.
- `freefirst`: munmap gives the frame back before the TLBs are invalidated;
  violates `TlbOk`.

The model has the descriptor empty between `CowBreak` and `CowMake`, so the
other thread faults on a page that is mapped. The handler finds it there again
under the lock and takes the access again.

Left out: the page tables above the leaf, which the address space keeps until
its end; the barriers of the invalidation; a page that stays the only user's
and is made writable in place, which is a change with no new frame.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `FaultMissing` | `mmap_region_file_page_in` | the frame is taken and filled with no lock held | the bytes of the file -- irrelevant to `LastWriteOk`: they stand for the zero the model fills in | `12e06185c33c` |
| `Install` | `mmap_region_file_page_in`, `mmap_region_find_empty`, `mmap_region_fault_in`, `process_image_user_copy_fault`, `address_space_hold` | one hold looks at the map and the descriptor and installs the page or gives it back | the stack, which grows by several pages in one hold -- irrelevant to `MappedOk`: each is looked at and installed as this one; which mmap the page is filled for -- irrelevant to `LastWriteOk`: the model has one kind of map | `8255a6802fdb` |
| `CowCopy`, `CowBreak`, `CowInvalidate`, `CowMake` | `address_space_make_writable`, `address_space_resolve_cow` | the copy, the empty descriptor, the invalidation and the new descriptor are inside one hold | the frame that has no other user left and is made writable where it is -- irrelevant to `NoLeak`: no frame changes hands | `2e3ea78f3c87` |
| `UnmapClear`, `UnmapInvalidate`, `UnmapFree`, `UnmapDone` | `mmap_region_unmap`, `mmap_region_unmap_held`, `mmap_region_clear_pages`, `address_space_hold_end` | the map goes, then the descriptor, then the TLB entries, then the frame, in one hold | that a range has many pages -- irrelevant to `TlbOk`: each goes through the same steps | `ac7fce919c72` |
| `MapAgain` | `mmap_region_take`, `mmap_region_take_held` | the map is made in one hold | a fixed mapping over an old one, which clears the old pages in the same hold -- modelled elsewhere: `UnmapClear` | `0694455fbb2c` |

## TlbShootdown.tla -- a TLB flush that other CPUs serve in an interrupt (#2738)

AMD64 masks interrupts with `cli`, and flushes a remote TLB by interrupting
the other CPUs and waiting for their answers. A CPU that waits with interrupts
masked never answers. Two such waits can wait for each other: a lock waiter
for the holder that flushes, or two senders for each other. arm64 broadcasts
the invalidation in hardware, so the model is of a port that is not written;
its purpose is the rule that the paths must keep.

Three CPUs, one operation each, one for each known place: a user fault that
copies a page, a signal delivery at a return to user, the stack growth for a
signal frame on the system call path, the release of a kernel stack, the reap
of a dead address space, or a taker of the run lock that flushes nothing.
`TlbOk`, `StackOk` and `RootOk` (no TLB names a user frame, a kernel stack or
a page of a dead address space that was given back) hold, and TLC finds no
deadlock.

`fixed` is the form each place takes: interrupts open before the maps lock,
the growth with no mask of its own, the stack's flush sent with no masking
lock and with interrupts open, and the stack given back after the answers.
The reap has two forms: `fixed` sends its flush with interrupts open, and
`localreap` sends nothing because no CPU has the dead root loaded. The kernel
has the second: `RootLeft` in kernel/mm/address_space.tkb is its premise. Each
control is one step away:

- `maskedfault`: the fault keeps interrupts masked, as arm64's did before
  #2738; deadlock.
- `maskeddeliver`: the delivery keeps the mask that the return hook is entered
  with, as it did before #2738; deadlock.
- `maskedgrow`: the stack growth masks itself around the maps lock, as it did
  before #2738; deadlock.
- `flushlocked`: the stack's flush is sent under the run lock or the
  spare-stack lock; deadlock.
- `maskedreleaser`: the flush is sent with no lock, by a caller that is still
  masked; deadlock, two releasers waiting for each other. Dropping the lock is
  not enough.
- `maskedreap`: the reap sends its flush masked; deadlock, two reapers.
- `lockhandler`: the flush handler takes the maps lock; deadlock.
- `loadedroot`: the reap sends nothing while another CPU has the dead root
  loaded, the premise of `localreap` broken; violates `RootOk`.
- `earlyfree` and `earlystack`: a user frame or a kernel stack is given back
  before the answers; violates `TlbOk` or `StackOk`. A stack's address is
  computed from its pages, so `earlystack` is also the address used again too
  early.

A masked sender deadlocks only with another masked wait, so one masked sender
alone passes in this model; the two release and reap controls have two.

Left out: the world stop, whose initiator waits masked and must send no flush
inside its window; a sender that is switched out while it waits; how the
requests are queued; a CPU that has stopped for good with interrupts masked;
and the flushes that x86 does not send at all (an ASID rollover without PCID,
and a mapping that goes from absent to present).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `FaultTake` | `process_image_user_copy_fault`, `address_space_hold` | the fault takes the maps lock, with interrupts as its entry left them | a fault that maps an absent page -- irrelevant to `TlbOk`: absent to present needs no remote flush | `4822dd94328f` |
| `CopyFlush`, `CopyDone` | `address_space_resolve_cow`, `address_space_pte_write`, `mmu_pte_replace` | break, invalidate everywhere, make, and the old frame goes back after that, all under the maps lock | the frame with one user that is made writable where it is -- irrelevant to `TlbOk`: no frame changes hands | `0dbf78cacf61` |
| `DeliverTake`, `DeliverCopies`, `DeliverDone` | `kernel_signal_return_deliver`, `kernel_signal_return_deliver_selected`, `syscall_signal_frame_write` | the delivery at a return to user takes the maps lock, and a write may copy a page under it | the signal taken and the frame's words -- irrelevant to `TlbOk`: they change no mapping; more than one hold in one delivery -- irrelevant to `TlbOk`: each takes the lock and drops it as this one does | `986e50d9d53b` |
| `GrowMask`, `GrowTake`, `GrowDone` | `syscall_signal_frame_write`, `process_image_handle_current_translation_abort` | the stack growth for a signal frame on the system call path, which takes the maps lock with no mask of its own | the pages that the growth installs -- irrelevant to `TlbOk`: absent to present needs no remote flush | `e604ea8b35b0` |
| `ReleaseUnmap`, `ReleaseFlush`, `ReleaseDone` | `kernel_process_retired_stacks_drain`, `kernel_stack_retired_flush`, `mmu_process_stack_release` | the invalidation is sent with no masking lock and interrupts open, and the stack goes back after it | the listing of a stack under the run lock and the lock of the stack tables, which the invalidation is sent under -- modelled elsewhere: `StackRetire.DrainUnmap`; the cache of spare stacks, which keeps a run mapped -- irrelevant to `StackOk`: a kept run changes no mapping | `b1c265697a31` |
| `ReapLocal`, `ReapOpen`, `ReapFlush`, `ReapDone` | `kernel_process_stack_switch_take`, `scheduled_process_reap_teardown`, `address_space_leave_root`, `address_space_flush_left_root`, `address_space_release_left_mappings` | the root of a dead address space is left by the CPU that reaps it, no other CPU is interrupted for it, and its pages go back after that: `ReapLocal`. The open form is the model's other one, which the kernel does not take | the one invalidation that arm64 broadcasts before the walk, and the single pages given back in it -- irrelevant to `RootOk`: no CPU has the root loaded, which `loadedroot` shows is what it rests on | `ce09450300b4` |

## StackRetire.tla -- a kernel stack flushed after its process is reaped (#2738)

A reap runs under the process-run lock, which masks interrupts, and an AMD64
TLB flush is served by interrupt (TlbShootdown.tla). So the reap only lists
the stack, and a later drain, with interrupts open, unmaps it, flushes it and
gives its pages back. A new stack can be made at an address as soon as the
old one there is given back, so an early give back is the address used again
under a stale TLB: the model has that case from the start.

Two CPUs, two stack addresses, up to two more stacks made at them. `NoStale`
(no TLB names pages that were given back) and `ReuseOk` (no TLB names an
earlier stack at an address that has a new one) hold, TLC finds no deadlock,
and under TLC `RetiredIsFlushed` holds: a listed stack is given back in the
end. That last property is what no type says. Its fairness is that a listed
stack is taken, which the drain points give: the idle loop, the return to EL0
from an interrupt, and the making of a process.

- `fixed` holds all of them.
- `earlyreuse` and `earlyfree`: pages are given back before the answers;
  violate `ReuseOk` and `NoStale`.
- `maskeddrain`: the drain sends its flush masked; deadlock.
- `drainlocked`: the drain holds the run lock across its flush; deadlock with
  a reap, which waits for that lock masked.
- `maskedmapper`: the maker of a stack waits for the lock of the stack tables
  with interrupts masked; deadlock.
- `nodrain`: no drain point is reached; violates `RetiredIsFlushed`.

Left out: the leaf table that a few stacks share, which is detached and
flushed under the same lock of the stack tables; the cache of one spare stack,
which keeps its mapping while it is used again; the record that holds a listed
stack, which is made under the run lock from a slot just freed, so that
listing never fails.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `MapWant`, `MapDo` | `scheduled_process_alloc_finish`, `kernel_stack_arena_lock`, `mmu_process_stack_map` | the descriptors of a new stack are written under the lock of the stack tables, which masks nothing | the invalidation after the write -- irrelevant to `NoStale`: an address goes from absent to present, and the flush that ended the earlier stack there is the drain's | `f7c717b9e709` |
| `RetireEnter`, `RetireList` | `scheduled_process_slot_remove`, `scheduled_process_exchange_spare_run`, `scheduled_process_retire_displaced`, `kernel_stack_retire`, `scheduled_process_retired_stack_list` | a removed process's stack, or the spare that it displaces, is listed under the run lock and no more | the run that stays as the spare -- irrelevant to `ReuseOk`: it keeps its mapping and its pages | `5487669c5203` |
| `DrainWant`, `DrainTake` | `kernel_process_retired_stacks_drain`, `scheduled_process_retired_stack_take`, `kernel_idle_loop`, `kernel_irq_return_complete` | the lock of the stack tables, then one hold of the run lock that takes a listed stack; the drain points are the fairness | which drain point runs -- irrelevant to `RetiredIsFlushed`: each takes the oldest listed stack | `4cecb3c6be4e` |
| `DrainUnmap`, `DrainGive` | `kernel_stack_retired_flush`, `mmu_process_stack_release` | under the lock of the stack tables: unlink, invalidate on every CPU, then give the pages back | the single descriptors and the shared leaf table -- irrelevant to `NoStale`: they end with the same invalidation, before the same give back | `0ae10726cf77` |

## ThreadGroupExit.tla -- how the threads of a process end (#2373)

The threads of a process share its address space and its descriptors, and the
leader gives them back when it is the last. A thread may end by itself, end the
process, or be in the middle of a clone when another ends it; the leader may
`execve`, which ends the others and goes on alone. Every step is one hold of
the process-run lock. An `execve` of another thread is left to the leader
(#2599): the thread marks every thread, itself and the leader too, and the
leader, which finds its mark or has already ended, makes the call as its own.

Three threads and at most one `execve`. `Safety` is `Alone` (nobody else has a
record when the leader gives the shared things back or replaces them),
`MarkedOk` (in a process that ends, every running thread is marked),
`WakeOk` (the leader does not sleep when it is the last) and `LeftOk` (the
leader is not gone while an `execve` is left to it). Under TLC, `Ends` is that
a process that ends gives everything back, and `Taken` that an `execve` that is
left is made or the process ends.

- `fixed` holds all of them.
- `noask`: a clone does not ask, in the hold that lets the new thread run,
  whether its maker is marked. The new thread joined the list after the walk
  that marks, and runs on; violates `MarkedOk`.
- `early`: a thread is counted out when it ends and not when it is reaped,
  while it still stands on its stack in the address space; violates `Alone`.
- `norecheck`: the leader registers for the wake and sleeps without asking
  again; violates `WakeOk`.
- `lost`: a leader that called `exit` ends without a look at what was left;
  violates `LeftOk`.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `CloneJoin` | `thread_group_join` | the record is counted and on the list in one hold | the rest of the record's making -- irrelevant to `MarkedOk`: the walk marks a record that is not published too | `cfc0a1918e28` |
| `ClonePublish`, `CloneTakeBack` | `kernel_process_clone_begin`, `scheduled_process_alloc_abandon` | the maker's signals are looked at in the hold that publishes the thread; a pending one takes the record back | a signal that is not the group's end, which makes the clone start again in the same way -- irrelevant to `Alone`: it makes fewer threads | `1c32bdff66e7` |
| `ExitOne`, `ExitAll` | `kernel_process_exit_settle`, `kernel_process_other_threads_kill`, `kernel_process_thread_kill`, `thread_group_exit_begin` | one hold marks the group and every thread on the list | the status, of which the first counts -- irrelevant to `Ends`: every status ends the process; the routing of signals to a thread that is left -- irrelevant to `MarkedOk`: a mark is the thread's own signal | `c8edca9ca0f2` |
| `Reap` | `thread_group_leave`, `thread_group_unlink`, `kernel_process_keyed_wake_one` | the record leaves the list and the count in one hold, which wakes the leader when it is alone | which CPU reaps -- irrelevant to `Alone`: the count falls with the record; the file-lock waiters that `kernel_process_keyed_wake_one` also wakes -- irrelevant to `WakeOk`: they are not the leader's wait for its threads | `0ef6ac075e98` |
| `Execve` | `kernel_process_exec_alone` | the marks, and the wait; the process goes on only when nobody ended it meanwhile | the new image -- irrelevant to `Alone`: it is made after the wait | `e3c738f38990` |
| `ExecveLeft`, `ExecveTake`, `LeaderTakes` | `kernel_process_exec_leave`, `thread_group_exec_leave`, `kernel_process_exec_take`, `thread_group_exec_take` | one hold leaves the call and marks every thread; one hold takes it and the leader's mark off | the call's arguments and the thread's signal mask -- irrelevant to `LeftOk`: they are copied in the same holds; a SIGKILL to the process, which wins -- irrelevant to `Taken`: the process ends | `845b1797aa39` |
| `LeaderAsk`, `LeaderRegister`, `LeaderAgain`, `LeaderPark` | `thread_group_wait_alone` | register, ask again, park | the switch to another process while the leader sleeps -- modelled elsewhere: `StackOwnership.Nap` | `653af2685e52` |

The kernel state behind the model, checked against the compiled kernels
(`docs/MODEL_STATE_CHECK.md`, #2141):

| Variable | Kernel state | Changed in |
| --- | --- | --- |
| `st` | `ProcessStateCell.value` | hold of `ProcessRunGuard` |
| `maker` | none: the cloning thread's own local, and no stored word | - |
| `marked` | `ProcessRunPart.own_pending` | hold of `ProcessRunGuard` |
| `members` | `ThreadGroup.members` | hold of `ProcessRunGuard` |
| `ending` | `ThreadGroup.exiting` | hold of `ProcessRunGuard` |
| `execing` | none: the leader's own control flow in `kernel_process_exec_alone` | - |
| `execs` | none: the model's bound on `execve` | - |
| `left` | `ThreadGroup.exec_left` | hold of `ProcessRunGuard` |
| `woken` | `ProcessWaitPart.ext2_wait_key` | hold of `ProcessRunGuard` |

| Accessor | Why its callers are the writers |
| --- | --- |
| `scheduled_process_block` | a transition on a `Running` token; the caller decides to block |
| `scheduled_process_yield` | a transition on a `Running` token; the caller decides to give the process up |
| `scheduled_process_wake` | a transition on a `Blocked` token; the caller decides what woke it |
| `scheduled_process_wake_keeping_wait4` | a transition on a `Blocked` token, keeping the wait4 continuation |
| `scheduled_process_exit` | a transition on a `Running` token; the caller decides to exit |
| `scheduled_process_exited_take` | takes an `Exited` record for one reaper; the caller decides to reap |
| `scheduled_process_cancel_clone` | a transition on a `Constructing` token; the caller decides the clone failed |
| `scheduled_process_finish_clone` | a transition on a `Constructing` token; the caller installs the child's frame |
| `scheduled_process_publish` | the new record becomes `Constructing`; the caller is creating it |
| `scheduled_process_start_publish` | a transition on a `Ready` token; the caller decides to start it |
| `scheduled_process_start_on` | a transition on a `Ready` token; the caller decides to start it |
| `scheduled_process_start_observed` | the same start with its queue removal and note; the caller decides to start it |
| `scheduled_process_probe_start` | the same start for a probe's own process; the probe decides |
| `kernel_process_yield_handle` | yields the process a handle names; the caller decides which one |
| `scheduled_process_record_reset` | writes a record free before its removal; the caller decides to remove |
| `scheduled_process_slot_remove` | zeroes and frees a record; the caller decides to remove |
| `process_pool_alloc_held` | zeroes a new slot that nothing names yet; the caller is creating a record |
| `taken_signal_take_own` | the take of a signal sent to one thread; the caller decides which signal it takes |

| Writes with no action | Variables | Why it needs none | Reviewed |
| --- | --- | --- | --- |
| `fd_refcount_contention_probe` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `32b14497ba4b` |
| `kernel_process_clone_unselectable_probe` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `0c057cede87c` |
| `kernel_process_exit_continuation_probe` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `4d74ec5b6e84` |
| `kernel_process_exit_waiter_probe` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `d8636d82382f` |
| `kernel_process_probe_run_to_exit_locked` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `c72f40f7ab51` |
| `kernel_process_ready_order_probe` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `d6033669baf4` |
| `scheduled_process_probe_cycle` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `8bad760002d7` |
| `scheduled_process_probe_cycle_locked` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `07148f93d2df` |
| `scheduled_process_probe_publish_ready` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `5e51310f3cef` |
| `scheduled_process_probe_root_acquire` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `8efd02b475d5` |
| `scheduled_process_probe_root_release` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `eb2320593c56` |
| `scheduled_process_probe_second_reaper` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `cd217f16e1dc` |
| `scheduled_process_probe_start_and_yield` | `st` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `2e5f89773c44` |
| `scheduled_process_probe_slot_release` | `st`, `marked`, `woken` | irrelevant to `Alone`: a boot probe or contention fixture on records it made itself, which stand for no model process | `6f67d30988d5` |
| `kernel_process_boot_handoff` | `st`, `marked`, `woken` | irrelevant to `Alone`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `1e984858b048` |
| `kernel_process_init_publish` | `st` | irrelevant to `Alone`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `02268bc9df4d` |
| `kernel_process_start_handle` | `st` | irrelevant to `Alone`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `a2438dd16ffe` |
| `scheduled_process_alloc_boot_thread` | `st`, `marked`, `woken` | irrelevant to `Alone`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `fcb02cd5820c` |
| `scheduled_process_release_every_process` | `st`, `marked`, `woken` | irrelevant to `Alone`: boot or the reset between workloads, before peers dispatch, and the model starts at `Init` | `86bf1760af24` |
| `scheduled_process_alloc_pending` | `st` | irrelevant to `Alone`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `a8f87f91a9e8` |
| `scheduled_process_alloc_finish` | `st`, `marked`, `woken` | irrelevant to `Alone`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `7069211abf09` |
| `scheduled_process_alloc_unpublished` | `st`, `marked`, `woken` | irrelevant to `Alone`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `ed34200f216c` |
| `scheduled_process_reap_remove_record` | `st`, `marked`, `woken` | irrelevant to `Alone`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `a8e2011723f4` |
| `scheduled_process_retired_stack_take` | `st`, `marked`, `woken` | irrelevant to `Alone`: it zeroes the record that only held a listed stack (#2738), which stands for no process of the model | `a866319df330` |
| `process_signal_state_reset` | `marked` | irrelevant to `MarkedOk`: it creates, rolls back or removes a record that no core runs, outside the processes `Init` starts with | `c7e11b067440` |
| `thread_group_hold` | `members`, `ending`, `left` | irrelevant to `Alone`: it sets up the group of a process that has one thread, before any other names it | `2fe1fa8e43a3` |
| `kernel_process_block_current` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `da76773dd49d` |
| `kernel_process_schedule` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `a2081d86a58f` |
| `kernel_process_secondary_start` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `fd4717177569` |
| `kernel_process_schedule_reserved` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `78842ee28776` |
| `kernel_process_schedule_cancel_reserved` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `a36b5532a0db` |
| `kernel_process_secondary_start_reserved` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `505bab0ea50f` |
| `kernel_process_exit_reserved` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `2b64b81965bb` |
| `kernel_process_stack_idle_yield` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `50f25d3f4acc` |
| `kernel_process_tick_leave_excluded` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `7b2a3a2377bb` |
| `kernel_process_ext2_drain_land` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `76f020f156ec` |
| `kernel_process_ext2_wake` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `5d1040d008e0` |
| `kernel_process_futex_wake` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `7dfc6245a589` |
| `kernel_process_pipe_wake` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `d2d99a4d5753` |
| `kernel_process_poll_wake_locked` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `8018f3ac2d8b` |
| `kernel_process_terminal_settings_wake` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `77bf0ba13e66` |
| `kernel_process_uart_tx_wake_all` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `c2e2ab0ea925` |
| `kernel_process_uart_wake` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `2df821e0e6a0` |
| `kernel_process_tick_wake_one` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `5fd1b5bec150` |
| `kernel_process_wait4_wake_threads` | `st` | irrelevant to `Alone`: it moves a live thread between Ready, Running and Blocked, which the model holds as one state | `4c6757bd6098` |
| `kernel_process_clone_context_install` | `st` | modelled elsewhere: `ClonePublish` | `1c2a99c583bb` |
| `kernel_process_ext2_keyed_wake` | `st`, `woken` | irrelevant to `WakeOk`: it notifies the keys of file-system waits, and a wake the leader did not need only makes it ask again | `c26ea407517c` |
| `kernel_process_block_to_idle` | `st` | modelled elsewhere: `LeaderPark` | `b1d46bbab9a4` |
| `kernel_process_block_reserved` | `st` | modelled elsewhere: `LeaderPark` | `84ecdc636654` |
| `kernel_process_ext2_keyed_wait_prepare` | `woken` | modelled elsewhere: `LeaderRegister` | `7ba2eca04375` |
| `kernel_process_ext2_keyed_wait_clear` | `woken` | modelled elsewhere: `LeaderAgain` | `9f12e5c5e898` |
| `kernel_process_child_exit` | `st` | modelled elsewhere: `ExitOne` | `7de176229276` |
| `kernel_process_clone_rollback` | `st` | modelled elsewhere: `CloneTakeBack` | `dbc7eb32afbc` |
| `kernel_process_reap_claim` | `st` | modelled elsewhere: `Reap` | `83ca88b9fc64` |
| `kernel_process_current_termination_signal_take` | `marked` | modelled elsewhere: `ExitOne` | `a8a52ebcedec` |
| `kernel_process_current_caught_signal_take` | `marked` | irrelevant to `MarkedOk`: the mark is SIGKILL, which has no handler and which sigwait drops from its set | `f04cc9656e36` |
| `kernel_process_current_signal_take` | `marked` | irrelevant to `MarkedOk`: the mark is SIGKILL, which has no handler and which sigwait drops from its set | `e6c0c82b57c5` |
| `kernel_process_signal_wake` | `st`, `marked` | irrelevant to `MarkedOk`: it takes from a waiter only a signal in its sigwait set, which SIGKILL never is, and waking moves a live thread within one model state | `cc2810997961` |
| `kernel_process_signal_forget` | `marked` | irrelevant to `MarkedOk`: it drops a signal whose action is to ignore it or that moves to the group, and SIGKILL's action cannot be set | `d9ce183b8e10` |
| `kernel_process_signal_deliver_thread` | `marked` | irrelevant to `MarkedOk`: a signal sent to one thread adds a pending bit and removes none, so a mark stays | `b73bc8863ecc` |
| `taken_signal_restore` | `marked` | irrelevant to `MarkedOk`: it puts a taken signal back, so a mark stays | `b5715ebb8b5b` |

What the writes modelled elsewhere are:

- `kernel_process_clone_context_install` lets the new thread run, after
  `kernel_process_clone_begin` looked at the maker's signals (`ClonePublish`);
  the thread has been on the list since `CloneJoin`, so a mark made in between
  reaches it.
- The ending thread becomes `Exited` in `kernel_process_child_exit`, a later
  critical section than the marks of `ExitOne` and `ExitAll`. It stays counted
  until `Reap`, which is what `Alone` needs.
- The leader parks by blocking, in `kernel_process_block_reserved` or
  `kernel_process_block_to_idle` (`LeaderPark`).
- `kernel_process_reap_claim` takes an exited thread; its record leaves the
  group at its removal, which is `Reap`.
- A marked thread ends where `kernel_process_current_termination_signal_take`
  takes its SIGKILL.

## Futex.tla -- a futex wait and its wake (#2374)

Two threads wait for one word while it is 0, and may time out; a third changes
the word and wakes one of them, twice. A waiter puts itself on the queue, reads
the word and sleeps; the hold that puts it to sleep asks whether it is still on
the queue. `Safety` is `NoLostWake` (nobody sleeps whom the waker should have
found) and `Counted` (as many waiters answer 0 as the waker has taken off).
`AllEnd`, under TLC, is that both waits end without a timeout.
The wait for a record lock (`syscall_lock_set`, #2377) is this wait too: its
word is the table of locks, which `file_lock_set` reads after `futex_queue`,
and `futex_wake_shared` is a wake for as many as wait.

- `fixed` holds all of them.
- `readfirst`: the word is read before the thread is on the queue; violates
  `NoLostWake`.
- `noask`: the thread sleeps without a look at the queue; violates
  `NoLostWake`.
- `timeout`: a wait that timed out answers `ETIMEDOUT` though a waker took it
  off, so that wake reached nobody; violates `Counted`.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Enqueue`, `Read` | `syscall_futex_sleep`, `futex_queue`, `futex_unqueue` | on the queue first, then the word, and off again when it is another | the key: by address, or by physical address for a shared page -- irrelevant to `NoLostWake`: one word has one key while it is mapped; a fault of the read -- irrelevant to `Counted`: it leaves the queue as another word does | `3e0b9f089565` |
| `Sleep` | `kernel_process_futex_park`, `kernel_process_block_would_miss`, `futex_wait_woken` | the look at the queue is in the hold that publishes the sleep | the choice of the next process -- irrelevant to `NoLostWake`: it comes after | `f684de087a3d` |
| `Timeout`, `Answer` | `syscall_futex_sleep`, `futex_unqueue` | one hold takes the thread off and says whether it was on | a signal, which ends the wait as the deadline does -- irrelevant to `Counted`: the same hold decides; the record's deadline, cleared there -- irrelevant to `Counted`: the thread runs, and only a Blocked one's deadline is read | `75aa8e534065` |
| `Wake` | `futex_wake`, `futex_first`, `kernel_process_futex_wake` | the one that has waited longest is taken off and made to run in one hold | the bitset and the number to wake -- irrelevant to `NoLostWake`: a call with a number is that many wakes; requeue -- irrelevant to `Counted`: the thread stays on a queue and is taken off once | `10ad1385361f` |

## WorldStopRetry.tla -- the Busy/Partial retry, any initiator (#641)

The retry slice of the world-stop protocol. Any of three CPUs may need a
Complete stop (the workload profile; until #1738 an ASID rollover) and retries on Busy and Partial; any other
CPU may be interrupted into the hold pen, or be inside an IRQ-masked
section: a finite one holding the one modelled IRQ-masking lock, a spin on
that lock, or one longer than the spin budget. CPU startup and partial
membership are left to `WorldStop.tla`; generations are abstracted to "the
ack is for the live request" (a set every publication and release empties),
and `WorldStop.tla` checks the stale-ack window that leaves out. TLC covers
the whole graph, safety and liveness; Apalache checks `Safety` to length 4.

Properties:

- `Safety`: `StoppedWhileComplete` (a Complete token only while every
  other CPU is in the pen having acknowledged it), `AckedInPen` (only a CPU
  held for the live request counts as stopped), `NoFailStop`.
- `RetrySucceeds` (liveness): every CPU that needs a Complete stop gets one.
- `PenResumes` (liveness): every CPU in the pen leaves it. Release resumes
  exactly the CPUs that acknowledged; a CPU that never entered is untouched.

The assumptions the liveness rests on, each stated rather than proved:

1. **Spin budget.** `Timeout` (Partial) fires only while some target cannot
   acknowledge within the budget (`LongMasked`): it is masked longer than
   the budget, spins on a lock the initiator or a held CPU owns, retries
   with IRQs masked, or refuses the request. Every acknowledgement that can
   arrive is assumed to arrive within the initiator's spin budget.
   Variant `shortbudget` drops this and loses `RetrySucceeds`.
2. **Finitely many masked sections longer than the budget** (`longLeft`,
   one). A peer in DDB or the crash console, or a fault loop at EL1, keeps
   IRQs masked past the budget; each such Partial is retried. Variant
   `stuck` lets one never end and loses `RetrySucceeds`: a CPU spinning with
   IRQs masked cannot take the quiescent stop SGI, so every attempt ends
   Partial and the retrier livelocks, never with a Complete token. That is
   what Partial means here: some target was masked for the whole budget.
   The quiescent stop keeps that meaning on purpose (GitHub issue #920): a
   CPU that could own a lock is never held by it, so its work (the
   profile takes the run lock) cannot wait on a held CPU. The DEBUG stop is
   the one that reaches such a CPU -- the pseudo-NMI SGI above the GIC
   priority mask -- and is modelled by `NMI_STOP` below.
3. **A pending SGI is taken first.** The GIC keeps the SGI pending; an
   IRQ-open CPU takes it before its next instruction, so while it is
   pending an IRQ-open CPU only acknowledges (`Pending` guards its other
   steps).
4. **Fairness.** Steps a CPU takes without waiting on another (`Ack`,
   `PenExit`, `Exit`, `LongExit`, `Claim`, `Busy`, `Complete`, `Timeout`,
   `Finish`, `Retry`) are weakly fair. `Acquire` is strongly fair: an
   assumption, since `mutex_acquire`'s spin is not FIFO. Entering a masked
   section and needing a stop are not fair.
5. **One stop serves every waiter.** `Finish` empties `wants`: a retrier
   looks at the profile state again first and finds it started or finished.

Variants (`make modelcheck` requires each verdict):

- `fixed` holds `Safety`, `RetrySucceeds` and `PenResumes`, and reaches
  `Timeout` through the one long masked section.
- `failstop`: Busy and Partial fail-stop, #632's activation defect;
  violates `Safety` (`NoFailStop`).
- `core0ack`: only CPU 1's stop is acknowledged, #632's sender-decode
  defect in model form; loses `RetrySucceeds` for every other initiator.
- `maskedbackoff`: a retrier keeps IRQs masked between attempts (a caller
  that entered with IRQs masked); two such retriers time each other out
  forever; loses `RetrySucceeds`.
- `holdlock`: a retrier holds an IRQ-masking lock across its attempts; a
  peer spinning on it never acknowledges; loses `RetrySucceeds`. The
  compiler rejects this shape: `world_stop_machine_begin` declares
  `acquires_lock_10_world_stop`, below every other lock class, so calling it
  while any ranked guard is live is a lock-order error.
  `scripts/buildcheck_world_stop_rank.py` keeps that rank the lowest and
  allows the unranked `world_stop_machine_begin_holding_probe` only in the
  single-attempt `*_probe` functions that hold a pool guard on purpose.
- `stuck`, `shortbudget`: assumptions 2 and 1 dropped, as above.
- `debugstop` (#920): the debug stop (`NMI_STOP`), which a CPU also takes
  inside a masked section, a lock spin or a masked section that never ends,
  with work that takes no lock (`STOPPED_LOCKS` false). It holds `Safety`,
  `RetrySucceeds` and `PenResumes` even with a CPU masked for good -- what
  the escalation buys.
- `debuglocks` (#920): the same stop whose work takes the lock: a CPU held
  while it owns the lock is never released, and the work never finishes;
  loses `RetrySucceeds`. The compiler rejects this shape:
  the caller of `world_stop_debug_begin` (`starts_debug_stop`) must be a
  `debug_stopped` root, which reaches no lock and spends the token inside.

The kernel's retrier goes back to user space between attempts, where IRQs
are open. For a back-off inside the kernel, as the ASID rollover's was until
#1738, the compiler rejects `maskedbackoff`'s shape (#809): the function
declares `requires_irq_unmasked`, and reaching it from an `interrupt` or `exception` root, while an IRQ-masking
or lock guard is live, or after a bare `disable_irq` or an unrestored
`mutex_irq_save` on the same path is a compile error (SPEC.md). What stays
outside: a mask the checker cannot see -- one set in assembly before the
Takibi entry, or behind an indirect call. No real run is checked
against this model (#810: world-stop events are not recorded, and no lock
orders them, so StackOwnershipTrace.tla's one-step-per-run-lock-hold
mechanism does not carry over).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Need`, `Retry` | `workload_busy_start_profile`, `workload_busy_record_progress` | the start and the end of a measured phase begin a stop with no lock held; after Busy or Partial the request is cleared and the process returns to user space, and a later report of the pair asks again | the profile's own state -- irrelevant to `RetrySucceeds`: it is written only under a Complete token; a pair that stops reporting -- irrelevant to `RetrySucceeds`: nobody then needs the stop | `2ed4d5dcd37a` |
| `Claim`, `Busy` | `world_stop_machine_begin`, `world_stop_machine_begin_holding_probe`, `world_stop_claim` | any CPU may claim; a held gate answers Busy at once | the bounded wait for a CPU-start holder (#556) -- modelled elsewhere: `WorldStop.StartReserve`; generation exhaustion -- irrelevant to `RetrySucceeds`: a 64-bit counter is not exhausted by any run | `49a6f24cb306` |
| `Complete`, `Timeout`, `Finish` | `world_stop_begin_claimed`, `machine_stop_release`, `machine_stop_partial_release`, `world_stop_resume` | Complete only when every other CPU acknowledged the live request; Partial when the budget runs out; release clears the request, then the gate | the spin count itself -- irrelevant to `RetrySucceeds`: assumption 1 states what the budget is assumed to cover; the rollover body -- irrelevant to `RetrySucceeds`: it runs under the Complete token and changes no stop state | `0f84e8444d95` |
| `Ack`, `PenExit` | `world_stop_hold`, `world_stop_interrupt_hold`, `kernel_world_stop_serve` | a CPU with IRQs open acknowledges the live request and spins until it is released or overtaken, and under the debug stop (`NMI_STOP`, #920) a masked or spinning CPU does too; the owner never holds itself | the two-step read-then-store of the hold -- modelled elsewhere: `WorldStop.Ack`; stopped-root publication -- irrelevant to `RetrySucceeds`: capture precedes ack, retirement follows pen exit, and neither changes stop state | `6a12fbefba70` |
| `Enter`, `EnterSpin`, `Acquire`, `Exit`, `LongEnter`, `LongExit` | `mutex_irq_save`, `mutex_irq_restore`, `irq_mask_opened`, `irq_mask_closed`, `irq_mask_cost_daif`, `mutex_acquire`, `mutex_release` | a masked section holding a lock, and a masked spin waiting for it; the stamp also pins the reviewed order of the IRQ-off profiling hooks, opened after the mask and closed before the restore (#1159, moved here from buildcheck_cpu_authority_mints.py by #1008) | which lock and what it guards -- irrelevant to `RetrySucceeds`: only whether a masked CPU can be blocked by the stop's owner matters, and one lock shows it | `b8f6c1ede3da` |

## SharedRegionTransfer.tla -- general partial authority and protocol handoff

This is a first B+C design layer for the shared DMA consumer, not an
implemented ownership feature. Two abstract cells represent disjoint
subregions. A nonempty reservation retains only its span; preparation,
publication, device access and completion observation are separate actions.
This distinguishes a resource's existence from the correctness of the
protocol that transfers it. The model is not a complete xHCI ring model.

The correspondence below identifies the existing consumer functions whose
contracts the general API must replace. In particular, the matching-event
predicate and typed reservation are proposed stronger contracts, not claims
that the current driver implements them. A passing model does not validate
those bodies or supply memory access authority.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Reserve` | `usb_ctrl_xfer`, `usb_bulk_xfer`, `xhci_run_command` | writes at the producer cursor need the ring's whole-region XhciRing Ready owner (usb_xhci_rings.tkb, decision S1); the reserved subregion itself is not a typed owner | ring wrap -- irrelevant to `Safety`: this layer treats the reserved span as abstract cells, and makes no wrap or ring-progress claim | `61482fa665f2` |
| `Prepare` | `usb_ctrl_xfer`, `usb_bulk_xfer`, `xhci_run_command` | each descriptor cell is initialized before publication | descriptor encodings -- irrelevant to `ReadyBeforeRead`: this property distinguishes initialized cells from uninitialized cells, not the meaning of their bits | `61482fa665f2` |
| `Publish` | `usb_ctrl_xfer`, `usb_bulk_xfer`, `xhci_run_command` | publication consumes CPU permission before the device may access the span: XhciRing's generated publishing edge cleans, moves the ring to InFlight, and only then rings the doorbell | cache visibility -- irrelevant to `ReadyBeforeRead`: this property tracks initialization, not whether backing memory contains the latest writes | `61482fa665f2` |
| `DeviceRead`, `DeviceComplete` | `usb_await_event` | environment actions represent device access and completed access to this span; completion truth is an explicit device assumption | device implementation -- irrelevant to `NoOverlap`: the environment nondeterministically reads or completes, and the invariant tests which authority the host holds | `adf2aacfd450` |
| `ForeignEvent`, `DiscardForeign`, `Observe` | `usb_await_event` | matching-event observation: an event is Matching only when its TRB Type, its TRB Pointer inside the request's TRBs and, for a transfer, its slot and endpoint are the request's (xhci_event_match.tkb); every other event is discarded without ending the wait | raw event decoding -- irrelevant to `Safety`: Matching and Foreign are abstract truth labels, and the decoder that distinguishes them is tested by linux_user/xhci_event_match, with TRB-address reuse excluded by the synchronous driver (TRUSTED_BASE.md) | `adf2aacfd450` |
| `Timeout` | `msc_abort_unobserved_transfer` | missing completion retains the pending authority | iteration bound -- irrelevant to `Safety`: timeout may occur at any point after publication and is never completion evidence | `9e405d6c96c0` |
| `ConfirmReset`, `ResetFailed` | `xhci_halt_and_reset`, `msc_abort_unobserved_transfer` | confirmed quiescence and failure are distinct; failure retains possible device activity | register polling -- irrelevant to `Safety`: confirmed reset is an explicit environment contract, not the act of requesting reset | `8c33971b76d3` |
| `Restart` | `usb_disk_initialize_stages`, `xhci_setup_rings_and_start`, `xhci_dcbaa_start`, `xhci_dcbaa_take_ready` | initialization requires quiescence and reclaims retained authority; failure cannot grant it | reset register ordering -- irrelevant to `Safety`: this layer checks authority reclamation, not whether the hardware accepts a new session; Enable Slot and Address Device validation -- irrelevant to `Safety`: refusal after the existing reset cannot confer reclamation authority | `b0965fe33acf` |

Properties: `NoOverlap` excludes simultaneous CPU authority and device
activity on a cell; `ReadyBeforeRead` excludes reading an unprepared cell.
`Safety` is their conjunction. TLC checks the complete finite state space;
Apalache typechecks it and checks shallow traces. No liveness, capacity,
wrap, endpoint recovery, session-identity or cache-order proof is claimed.

The fixed variant passes. Each independent control violates `Safety`:

- `early`: publication before every reserved cell is prepared;
- `foreign`: reclaim on an unrelated completion while the device is active;
- `timeout`: reclaim on a timeout alone;
- `failedreset`: restart after failed reset while device activity remains.

The next connection to code needs general protected backing storage and
retained region ownership, then generated permissions that carry that same
region. An erased state token over independently accessible memory would
not establish `NoOverlap` in the implementation.

### protocols/ -- the same protocol as a Takibi declaration

`protocols/RegionTransfer.tkb` states this protocol as a Takibi `protocol`
declaration (SPEC.md, "Protocol Declarations"). `make modelcheck` runs
`takibi --generate tla` on every `protocols/*.tkb` into `_build/models/generated/`
and checks the output; nothing generated is tracked. The fixed declaration
passes, and `RegionTransferEarly_faulty.tkb`, which drops `requires
prepared`, violates `Safety` as the handwritten `early` control does. The
`foreign`, `timeout` and `failedreset` faults cannot be declared at all:
the compiler rejects a witness without a request identifier and a
transition out of a `device` state without a `completes` or `quiesces`
witness, so those three are compiler rejection tests rather than models.
A state's data fields (GitHub issue #1395: XhciEvents' dequeue index and
cycle, XhciRing's enqueue index and cycle) are not in the generated model:
it checks region authority only, and makes no claim about ring progress or
cursor values.
`TxTransfer.tkb`, `RxTransfer.tkb` and `PacketBuffer.tkb` are device
protocols (GitHub issue #778): their models add cached, dirty and stale
cells and `CacheCoherent`, and each edge's cache step comes from the rule
the wrappers are generated by. The generator always emits that step, so
the fault controls are generator-side: `--internal-tla-omit-cache publish`
(tx and rx) and `finish` (rx) leave it out of the model, giving
`TxTransfer_omitpublish`, `RxTransfer_omitpublish` and
`RxTransfer_omitfinish`, each of which must violate `Safety`.
`RxTransfer.tkb`'s `peek` is a `snapshot` observation (GitHub issue #801):
its model step reads one held cell after the generated per-element
invalidate, and `--internal-tla-omit-cache refresh` gives
`RxTransfer_omitrefresh`, which must violate `Safety` as well. The
invalidate and the copy are one step: a device write between them makes
the copy old, which the consumer's protocol handles, not incoherent.
`LiveTable.tkb` and `LiveRing.tkb` have a `device access write` state
(GitHub issue #2550), memory that the device reads while the CPU writes it.
Their models add the CPU's `Store` (a table's element with its clean) or
`Push` (a ring's entry, not yet clean) while the device may read, and the
kick edge, whose clean comes before the device may see the new entries.
`--internal-tla-omit-cache store` leaves the clean out, giving
`LiveTable_omitstore` and `LiveRing_omitstore`, which must violate `Safety`.
The order of an entry and the index is the litmus test VirtioAvail's: the
model has no index.
The generated model keeps one cache rather than composing the two cores'
lines of `DmaCacheVisibility.tla` below. The generated cache steps are
whole-region or per-element maintenance by address; whether that
maintenance reaches the other core's lines and survives a holder migration
depends only on the builtin (`dma_prepare_tx`, `dma_prepare_rx`,
`dma_finish_rx`), not on the declaration, and `DmaCacheVisibility.tla`
already checks it, with `localinvalidate` as the control. Per-core lines
in every generated model would double the three cache sets and add a
holder variable for no declaration-dependent fault.
Generated actions are named after the declaration's
transitions and observations, so they have no action-table rows: the code
they will map to is the sealed permission API generated from the same
declaration, not yet built. Until then the handwritten table above remains
the reviewed correspondence.

## DmaCacheVisibility.tla -- what a CPU reads after a receive handoff (#625)

FixedDmaOwnership.tla checks who holds a fixed allocation's authority. This
model checks what the holder then reads. It keeps the data: two cores'
cache lines (`lst`, `lval`), backing memory (`mem`), the device's write and
completion, and the holder's prepare / completion / finish sequence. A
ghost `truth` holds the latest defined contents; `dma_begin_rx` makes them
undefined until the device writes. Ownership and visibility are separate
variables: `phase` and `holder` say who may access, the line states say
what an access returns.

The receive path checked is the MSC CSW allocation `MscCswReceive` on RPi5
(`kernel/platform/rpi5/usb_xhci_dma.tkb`), a 64-byte `dma_fixed` record
aligned to 64; the other fixed receive records use the same builtins and
the same lowering. One line stands for the allocation: every line is
maintained by the same loop, and the `dma_fixed` placement rule keeps any
other object out of them.

**The lowering modelled** (`lib/llvm_gen.ml`, AArch64): `dma_begin_rx` is
`dma_prepare_rx`, which emits `dc ivac` over the range, `dsb ish; isb`,
then `dsb sy`. `dma_finish_owned_rx` is `dma_finish_rx`: `dsb sy`, the
same `dc ivac` loop, `dsb ish; isb`, `dsb sy`. `usb_await_event`'s poll
takes an XhciEvents snapshot of the entry at the dequeue index: the word with
the Cycle bit, and then the TRB (`snapshot first dw3`, GitHub issue #2493).
Before each of the two reads stands the same `dma_finish_rx` lowering over that
entry's lines; its leading `dsb sy` also completes any earlier maintenance
before the completion is read.

**Hardware assumptions.** These are enabling conditions of actions, not
properties, and the model proves nothing about them:

- The kernel maps the allocation Normal write-back, Inner Shareable
  (`kernel/arch/arm64/mm/mmu.tkb`: MAIR index 1 = `0xff`, descriptor
  `0x705`). CPU caches are coherent with each other and not with the RP1
  PCIe master. Any core may speculatively fill a clean copy, or evict a
  line, at any time whoever holds authority (`SpecFill`, `Evict`).
- `dc ivac` by VA to the point of coherence reaches every cache of the
  Inner Shareable domain. On a dirty line it discards the data or may
  write it back first (as when executed as `dc civac`); the model allows
  both.
- `dsb` completes all earlier cache maintenance before any later
  instruction executes, and orders it after earlier loads (Arm ARM DDI
  0487, ordering and completion of data cache maintenance instructions).
- `CTR_EL0.DminLine` and the writeback granule `CTR_EL0.CWG` are at most
  64 bytes (`DMA_CACHE_LINE`), as on Cortex-A76; otherwise the loop's
  rounding would reach a neighbouring object's line.
  Checked at bring-up on every core, which halts otherwise
  (`kernel_cache_geometry_require` in `kernel/init/boot_prologue.tkb`,
  decoding tested by `linux_user/cache_geometry`; GitHub issue #759).
- The device's data writes reach memory before its Transfer Event can be
  observed (PCIe posted-write ordering; xHCI 1.2, 4.11.3.1), and a
  confirmed halt ends its writes (xHCI 1.2, 5.4.1.1). A completion event
  that overtakes its data is outside the model.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `CpuWrite`, `CpuRead` | `msc_csw_receive_attempt` | a CPU access through `dma_cpu_slice` while the holder has CPU authority; a read returns the holder's line, another core's dirty line, or memory | which bytes are touched -- irrelevant to `ReadsCurrent`: every line of the allocation is maintained identically | `d1199f508d0a` |
| `Handoff` | `msc_csw_put`, `msc_csw_take` | the CPU token stored on one core and taken on another, after the finish's barriers completed | the mutex instructions -- irrelevant to `ReadsCurrent`: they move no line, and the finish's `dsb` completed the invalidate before the put | `4311ac6127b7` |
| `BeginRx`, `PrepareInvalidate`, `Submit` | `msc_csw_receive_once`, `usb_bulk_in` | `dma_begin_rx`'s invalidate completed before the doorbell; the contents become undefined | the TRB and doorbell encoding -- irrelevant to `DeviceDataKept`: only the order of the doorbell after the invalidate matters to the line | `36a36cdc3ba2` |
| `DeviceWrite`, `DeviceComplete` | `usb_bulk_in` | the device writes memory directly, then makes its completion observable | the 13-byte span inside the 64-byte line -- irrelevant to `ReadsCurrent`: the CPU reads only bytes the whole-line invalidate covered | `e1f0cb0452ab` |
| `ObserveCompletion` | `usb_await_event` | the final Transfer Event observed after the poll's barrier | event decoding -- modelled elsewhere: `SharedRegionTransfer.Observe` | `adf2aacfd450` |
| `Timeout`, `ConfirmReset`, `ResetFailed` | `msc_abort_unobserved_transfer`, `xhci_halt_and_reset` | a confirmed halt ends device writes; a failed one keeps Device authority and no CPU access follows | the retained token's storage -- modelled elsewhere: `FixedDmaOwnership.PutDma` | `b6179fe34f51` |
| `FinishInvalidate`, `Finish` | `msc_csw_receive_once` | `dma_finish_owned_rx`'s invalidate ordered after the completion and completed before CPU authority returns | `dsb sy` versus `dsb ish` scope -- irrelevant to `ReadsCurrent`: either completes the maintenance for every Inner Shareable core | `f07ba615a82c` |

Properties: `ReadsCurrent` -- a permitted read returns the latest defined
contents, so a read after a completed receive sees the device's data;
`DeviceDataKept` -- no CPU-dirty line is written over device data before
the finish; `NoReadWhileDeviceActive` -- the composition with
FixedDmaOwnership, reads only with authority; `CoherentCaches` -- a dirty
line is the only copy. `Safety` is their conjunction with `TypeOK`. TLC
covers the whole state space with two cores and one transfer; Apalache
typechecks and runs shallow traces.

The fixed variant passes. Each control removes one step of the lowering:

- `noprepare`: no prepare invalidate. A dirty line from an earlier CPU
  write is evicted over the device's data (`DeviceDataKept`).
- `unpublished`: the prepare's trailing barrier dropped, so the doorbell
  may precede the invalidate (`DeviceDataKept`).
- `nofinish`: no finish invalidate. A clean line speculatively filled
  while the device owned the buffer is read (`ReadsCurrent`).
- `earlyinvalidate`: the finish's leading `dsb sy` dropped, so the
  invalidate may be performed before the completion or reset is observed
  and a later speculative fill brings stale data back (`ReadsCurrent`).
- `lateread`: the finish's trailing barriers dropped, so the read may be
  performed before the invalidate (`ReadsCurrent`).
- `localinvalidate`: the invalidate reaches only the issuing core. A line
  dirty on the other core survives the prepare (`DeviceDataKept`); this is
  why the model has two cores.

What this does not prove: the Arm memory model itself. The barrier
semantics above are assumed, not derived; an abstract interleaving model
can show that each barrier the lowering emits is needed under them, but
not that they describe the silicon. An architecture-level check (for
example an axiomatic Arm model extended with cache maintenance) would be
the evidence for that part. Live metadata refresh (a protocol `refresh` step) is
not modelled; transmit cleaning is DmaTxReadBorrow.tla's.

## DmaTxReadBorrow.tla -- reading a buffer the device is transmitting (#740)

The transmit direction of DmaCacheVisibility.tla, with the question #740's
packet pool needs answered first: may the CPU READ a buffer while the
device owns it for reading? Same two-core cache environment and assumptions; `sent` is a ghost
of the contents at the doorbell, and the device reads memory only.

The lowering modelled is a `tx` publishing edge (`__protocol_dma_clean`:
`dc cvac` over the region, then `dsb`), the state change and the doorbell.
The maintained consumers are the virtio-net and GEM packet pools (#740).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `CpuWrite` | `net_transmit_ready`, `virtio_net_send_built` | a write through the Free owner's bytes on any core | which bytes -- irrelevant to `DeviceReadsPosted`: every line of the region is cleaned identically | `ae925f2c06f3` |
| `Clean`, `Post` | `virtio_net_send_built`, `net_transmit` | the generated clean completed before the state change and the doorbell | the descriptor encoding -- irrelevant to `DeviceReadsPosted`: only the doorbell's order after the clean matters to the line | `78d5e8dc43dc` |
| `DeviceRead`, `Complete` | `virtio_net_tx_finish` | the device reads memory while posted; the completion observation compares a live used-ring index with the capability shadow passed by its sole caller, then the witness returns the owner to the CPU | the bounded wait and expiry -- modelled elsewhere: `FixedDmaOwnership.Timeout` | `4a7176e3beb0` |

`CpuRead` in the posted phase is the read-only borrow; no kernel function
takes it.

Properties: `DeviceReadsPosted` -- the device transmits what the CPU had
written at the doorbell; `ReadsCurrent` -- a CPU read, the borrow while
posted included, returns the latest write; `CoherentCaches`.

The fixed variant passes: a read while posted is safe, because the device
writes nothing, the clean left every line equal to memory, and no write
can happen while posted. Controls:

- `writewhileposted`: a write while posted, then an eviction, changes what
  the device reads (`DeviceReadsPosted`). This is why a device state has
  no write accessor and the borrow is read-only.
- `noclean`: the doorbell without the clean; the device reads stale memory
  (`DeviceReadsPosted`).

The result holds for a `tx` device state only. In an `rx` state the device
writes, and a read there is DmaCacheVisibility's `NoReadWhileDeviceActive`
violation; a snapshot is the only read of an `rx` state.

## PoolGeneration.tla -- a pool slot's generation in a word of its own (#2421)

With 32-bit words a `RegionPool` slot has two words: its state with its pins,
and its generation. `region_pin` loads both and swaps the first, so the swap
no longer covers the generation. The model asks what keeps the two together.

Memory is weak: a load may answer with an old value of a word unless an
acquire has taken over what a release left. The generation word has plain
accesses only. A handle is a number that anybody keeps and uses at any time,
and each allocation has an identity that never repeats. `RightAllocation`
says that a handle takes or pins only the allocation that it was made for,
and that `region_give` and `region_pin_generation` answer with the right
generation. `StoppedReadOk` says the same for a reader that has stopped every
CPU between any two steps.

`fixed` holds. `anyorder` holds too: there the state word orders nothing and
`region_alloc` writes the two words the other way round. So the pool's lock
alone keeps the words together, and `region_pin` needs no stronger operation
than it has. The controls:

- `pinunlocked`: `region_pin` without the lock. The slot is freed and
  allocated again between the loads and the swap, and the old handle pins the
  new record. A lock-free pin would need another protocol on such a target.
- `noorder`: the lock excludes but orders nothing, and neither does the state
  word. A stale generation is read beside a new state.
- `nozero`: `region_pool_grow` leaves what the chunk held in the generation
  word. `region_handle_current` makes a handle of it, which a later allocation
  answers to.
- `wrap`: the pool's counter starts again.

Bounds: two CPUs with one permission or pin each, two generations (three
allocations in `wrap`), nine writes of the state word. New values go to the
end of a word's history, so two unordered stores in either order are not
modelled; every store of the generation is under the lock. The riscv32 lock
itself is `litmus/PoolGeneration.litmus`.

The same functions serve both word sizes, and on arm64 one word holds
everything, which is a special case: each step then reads and writes both
halves at once.

The code is the compiler's built-in text (`lib/region_builtin.ml`). The call
graph has no body digest for it, so no stamped table can follow a change there.
The compiler test "pool words: the generation's readers and writers" fails when
a function that is not listed here reads or writes a generation. What each
action stands for:

- `AllocFirst`, `AllocSecond`: `region_alloc`. The search finds a Free slot,
  the counter goes up, and the generation and the state are two stores with a
  window between them, all under the lock.
- `Give`: `region_give`, `region_hold`, under the lock. Held is not a state of
  its own: a Held slot is a Live one that takes no pin.
- `Take`: `region_take`, `region_take_held`, `region_probe_held`,
  `region_held_at`, under the lock.
- `Free`: `region_free`. The state word becomes Free; the generation stays.
- `PinState`, `PinGeneration`, `PinSwap`: `region_pin`, three steps under the
  lock. A swap that fails goes back to `PinState`.
- `PinnedGeneration`: `region_pin_generation`, by a pin's holder, no lock.
- `Unpin`, `Retire`: `region_unpin`, `region_retire`, the swap that succeeds,
  no lock. They touch the state word only.
- `HandleCurrent`: `region_handle_current`, `region_pool_next`: a handle of
  whatever the slot holds, in any state.
- `Regrow`: `region_pool_shrink`, then `region_pool_grow` at the same address,
  after somebody else wrote the chunk.
- `StoppedReadOk`: `region_pool_inspect_unproven`,
  `region_pool_generation_unproven`, whose callers hold `MachineStopped`.

## CrashTraceSnapshot.tla -- bounded crash trace copying

One reader and one slot have distinct old and new records. The writer can
overwrite the slot or reset before publishing a record with the same
sequence. Two independently copied words expose mixed records. Removing
the commit check allows an in-progress overwrite through. Removing the
generation check allows an old sequence to name a different record after
reset. The model interleaves word actions and checks the record identity
and payload only for accepted copies. Boot serializes reset and writing.
This model does not represent memory ordering or sequence wraparound.

| Action | Kernel functions | Modelled ordering | Dropped | Stamp |
| --- | --- | --- | --- | --- |
| `BeginReset` | `kernel_process_crash_trace_reset` | mark the boot reset generation odd before clearing commits | counter reinitialization -- irrelevant to `Coherent`: only commit identity reaches the reader | `908931439c1e` |
| `Invalidate` | `kernel_process_crash_trace_reset`, `kernel_process_trace_record` | clear the commit before any new payload | slot selection -- irrelevant to `Coherent`: the model picks the same slot in advance | `6760ed1b2bd4` |
| `EndReset` | `kernel_process_crash_trace_reset` | mark the cleared generation even | other slots -- irrelevant to `Coherent`: their commits cannot validate this slot | `908931439c1e` |
| `WriteFirst` | `kernel_process_trace_record` | store the first word after invalidation | other payload fields -- irrelevant to `Coherent`: two words can witness mixed payload | `20ef7d455e6b` |
| `WriteSecond` | `kernel_process_trace_record` | store a second independently observable word | remaining payload fields -- irrelevant to `Coherent`: all words use the same publication order | `20ef7d455e6b` |
| `Publish` | `kernel_process_trace_record` | publish the final sequence after payload | CPU and global ordering -- irrelevant to `Coherent`: the chosen slot alone can supply the examined record | `20ef7d455e6b` |
| `ReadGeneration` | `kernel_process_crash_trace_copy` | sample the generation before the scan | search for the latest commit -- irrelevant to `Coherent`: the reader is already testing one selected sequence | `40f30672376e` |
| `ReadCommit` | `kernel_process_crash_trace_copy` | read the selected slot's commit before copying | other slots -- irrelevant to `Coherent`: acceptance is per record | `40f30672376e` |
| `ReadFirst` | `kernel_process_crash_trace_copy` | read the first payload word | unused destination words -- irrelevant to `Coherent`: only accepted payload is returned | `40f30672376e` |
| `ReadSecond` | `kernel_process_crash_trace_copy` | read a second payload word | other payload words -- irrelevant to `Coherent`: two reads can witness mixing | `40f30672376e` |
| `RecheckCommit` | `kernel_process_crash_trace_copy` | the ending sequence must equal the opening commit | skipped records -- irrelevant to `Coherent`: the invariant concerns accepted records only | `40f30672376e` |
| `RecheckGeneration` | `kernel_process_crash_trace_copy` | discard the whole copy unless the opening generation was even and unchanged | zeroed destination tail -- irrelevant to `Coherent`: the count determines the returned prefix | `40f30672376e` |
| `Done` | No kernel operation; a quiescent stutter | the reader has finished and the writer committed | later overwrites -- irrelevant to `Coherent`: the selected copy cannot run again | `e3b0c44298fc` |


## Ext2KeyedWait.tla -- unlock racing a keyed wait (#1481)

Two waiters pursue one live lock incarnation. Each tries once without
registering. A Busy result must register before retrying. The initial owner
releases the lock and notifies in separate actions. The property excludes a
Blocked waiter after that notification. The negative variant leaves a
Running waiter's matching registration intact, allowing it to publish
Blocked after the only wake. This checks the bounded lost-wake window.
It omits later lock owners, retirement, task reuse, IRQ delivery and
physical context-switch behavior.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `FastTry` | `syscall_ext2_position_take`, `ext2_position_try_take` | One atomic try before taking the run lock | I/O after success -- irrelevant to `NoLostWakeup`: acquisition ends the attempt | `2ff0127d5aa3` |
| `Register` | `kernel_process_ext2_keyed_wait_prepare` | Register a contending attempt before retry, serialized by the process-run lock | Other keys and task generations -- irrelevant to `NoLostWakeup`: the two modeled waiters keep one live incarnation | `7ba2eca04375` |
| `TryAcquire` | `ext2_position_try_take` | Busy or success at the position lock | I/O and later acquisitions -- irrelevant to `NoLostWakeup`: the model ends this attempt once acquired | `fadfba5386ae` |
| `ClearAcquired` | `kernel_process_ext2_keyed_wait_clear` | Clear the successful waiter's registration in a separate critical section | User delivery -- irrelevant to `NoLostWakeup`: a successful waiter does not publish Blocked | `9f12e5c5e898` |
| `PublishBlocked` | `kernel_process_block_to_idle`, `kernel_process_block_would_miss` | Recheck the key under the same guard that publishes Blocked | Stack save and resume -- irrelevant to `NoLostWakeup`: this property is about Blocked publication under the run guard, before departure | `2e6bff17fcd2` |
| `Unlock` | `ext2_position_give`, `syscall_ext2_position_give` | Physical unlock precedes notification | Offset and position operations -- irrelevant to `NoLostWakeup`: only availability and the matching wake affect the property | `2e860d135d99` |
| `Notify` | `kernel_process_ext2_keyed_wake`, `ext2_wait_key_notify` | For each matching registration, clear the key and wake a Blocked task under the process-run guard | Each comparison's address and generation -- irrelevant to `NoLostWakeup`: all attempts target the same live key. Wrong-key cases are outside this model | `17e0da2c8957` |

## SlotPoolWait.tla -- a slot's release with a wake hint (#1586)

Two waiters want the one slot of a scratch pool that is still held. The
initial owner and either waiter can take and release it. A later owner may
run while an older release's hint check, claim, or notification is
outstanding. The invariant excludes a Blocked waiter after the slot and every
release notification are gone. TLC exhausts the finite interleavings at this
bound. Apalache checks the controls up to eleven steps and `fixed` up to
four (#1587): TLC exhausts `fixed`'s state graph (636 distinct states,
depth 21, no depth bound), so its Apalache run only shows that it runs.
Leaving an early registration live or failing to publish the hint violates
the invariant. Publication and release are separate interleaved actions here.
AArch64 ordering, process reuse, signals and stack-switch correctness are
outside this model. The lock of a TCP connection used the same protocol until
it became a TaskMutex (#1957, TaskMutexAdaptive.tla).

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `FastTry` | `syscall_slot_acquire` | the first pass that finds the slot held leaves the attempt to register | the work under the slot -- irrelevant to `NoLostWakeup`: the waiter cannot publish Blocked after acquiring | `b771137eed53` |
| `Register` | `slot_pool_wait_arm`, `kernel_process_ext2_keyed_wait_prepare` | exact registration of the pool's key before the next pass | other pools' keys -- irrelevant to `NoLostWakeup`: both waiters want one pool | `9f6b1d145d1a` |
| `PublishHint` | `slot_pool_wait_arm` | the pool's sleeper word is set before the next pass | where the word is -- irrelevant to `NoLostWakeup`: the hint is a single cell of the pool | `0d3e2532c0df` |
| `TryAcquire` | `syscall_slot_acquire` | the pass can acquire or still find the slot held | the other slots of the pool -- irrelevant to `NoLostWakeup`: any of them ends the wait as this one does | `b771137eed53` |
| `ClearAcquired` | `slot_pool_wait_finish`, `kernel_process_ext2_keyed_wait_clear` | a successful waiter clears its registration | the system call's return -- irrelevant to `NoLostWakeup`: this waiter does not publish Blocked | `78f74f6f7ed7` |
| `PublishBlocked` | `kernel_process_task_mutex_park`, `kernel_process_block_would_miss` | the scheduler serializes the registration recheck and the publication | register save and return -- irrelevant to `NoLostWakeup`: the modeled state is the published Blocked state | `07c2ac467c78` |
| `Unlock` | `syscall_slot_release` | the free slot word is stored before the sleeper word is looked at | the slot's contents -- irrelevant to `NoLostWakeup`: nobody reads them in between | `ee524c19b466` |
| `CheckHint`, `ClaimHint` | `slot_pool_wait_release` | a load finds whether a claim is needed; a successful compare-exchange clears the hint and obligates a notification | the exact atomic instruction -- irrelevant to `NoLostWakeup`: the claim is one atomic transition | `c0294c3aafbd` |
| `Notify` | `kernel_process_ext2_keyed_wake`, `ext2_wait_key_notify` | matching registrations are cleared and Blocked waiters wake | the ready list's order -- irrelevant to `NoLostWakeup`: reaching Ready ends this instance of Blocked | `17e0da2c8957` |

## TaskMutexAdaptive.tla -- adaptive TaskMutex spin and park (#638 R2)

Maintainer decisions D8 = D and D22: every TaskMutex acquire spins only
while the owner recorded in the lock word runs on a CPU, with no spin
bound, and otherwise registers, publishes the wake hint, retries once and
parks. One owner and one waiter share NCPU CPUs; the owner may be
preempted once while holding the lock. `NoLostWakeup` and, under weak
fairness, `WaiterProgresses` hold for one and two CPUs. Controls: `nohint`
loses the wakeup (`NoLostWakeup`), and `blindspin`, which spins until the
word is free whatever the owner's state, never progresses on one CPU
(TLC temporal). The lock of a TCP connection is one of these (#1957).
Multiple waiters, wake ordering and signals are left to SlotPoolWait.tla and
Ext2KeyedWait.tla.
Two modes stand for the open choices after D22. `flag`/`flag2` keep the
wake hint as a WAITERS bit in the lock word: registration sets it by a
compare-and-swap on the held word, and release swaps in the free word and
claims the bit it returns. Their controls `flagnobit` and `flagstore`
(release by a plain store, dropping the bit) lose the wakeup
(`NoLostWakeup`). `fallback`/`flagfallback` let the park find no ordinary
stack; the waiter drops its registration and spins, preemptibly, until the
word is free, and still progresses under the strong fairness the spec
states for the owner's dispatch and the fallback spin's exit.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Dispatch`, `PreemptOwner`, `OwnerExit` | `kernel_process_block_current` | a Ready task runs on a free CPU; the holder may lose its CPU while holding | affinity and run-queue order -- irrelevant to `NoLostWakeup`: the model already allows every placement | `da76773dd49d` |
| `Try`, `Retry`, `Acquired` | `task_mutex_trylock`, `task_mutex_try_owner` | one compare-and-swap of the owner into a free word | data access after acquire -- irrelevant to `NoLostWakeup`: the waiter cannot publish Blocked after acquiring | `281c062bb716` |
| `SpinExit` | `task_mutex_acquire` | the spin ends when the word is free or its owner is not running | spin timing -- irrelevant to `NoLostWakeup`: a spinning waiter is not Blocked | `1ecf81777b64` |
| `Register` | `kernel_process_ext2_keyed_wait_prepare`, `task_mutex_acquire`, `task_mutex_mark_waiters` | exact registration, then the hint (the WAITERS compare-and-swap on the held word it read), before the retry or park | other keys -- irrelevant to `NoLostWakeup`: one lock is modelled | `1c59989b1acc` |
| `Park` | `kernel_process_ext2_ordinary_park`, `kernel_process_ext2_limited_park`, `kernel_process_block_would_miss` | the registration recheck and Blocked publication are one step (the frame-free TaskMutex sleep of #1586 departs to idle through the limited park) | register save and return -- irrelevant to `NoLostWakeup`: the modelled state is the published Blocked state | `40e560b20aa1` |
| `Unlock`, `CheckHint` | `task_mutex_release`, `task_mutex_wake`, `kernel_process_ext2_keyed_wake` | the free word is stored before the hint is claimed; a claim wakes the registered waiter | the compare-exchange instruction -- irrelevant to `NoLostWakeup`: the claim is one atomic transition | `28d52e0895fa` |
| `ParkFails`, `FallbackExit`, `PreemptWaiter` | `kernel_process_task_mutex_park`, `task_mutex_acquire` | a park that finds no ordinary stack drops the registration; the waiter then spins, preemptibly, until the word is free (an acquire that finds no task at all spins without registering, which the model's spinning waiter already covers) | why the stack is missing -- irrelevant to `NoLostWakeup`: a spinning waiter is not Blocked | `f25484241fe9` |
| `UnlockOther` | `task_mutex_release`, `task_mutex_wake` | (#1586) a holder of two TaskMutexes releases the other first; the wake keyed by its owner tag reaches the waiter of the lock still held, which retries | waiters of the other lock -- irrelevant to `MutualExclusion`: its release and check are the protocol of `Unlock` and `CheckHint` | `bbc80f3d059c` |

## Ext2ReaderAdmission.tla -- fatal interruption during guarded reader admission

One reader retains its position guard while a mutation prevents admission.
Ending the mutation and waking the reader are separate actions. A fatal
signal wakes an already Blocked reader. The recheck of mutation and fatal
state before publishing Blocked closes the earlier arrival windows.
The reader opens the fatal-signal wait scope after failed admission.
The model covers one mutation and one reader, with separate negative
variants for a missing wait scope and a missing fatal recheck. It omits
process reuse, guard teardown, and physical context switching.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `TryEnter` | `syscall_ext2_wait_for_position_reader`, `kernel_ext2_read_enter` | Reader admission observes whether a mutation prevents entry | Reader counts after successful admission -- irrelevant to `NoReleasedSleeper`: a counted reader leaves the admission loop | `3d30c801013d` |
| `ArmWait` | `kernel_process_ext2_reader_park_with_position`, `kernel_process_ext2_reader_wait_mark` | Open the reader wait scope and latch a pending fatal signal under the process-run guard | Task identity failure -- irrelevant to `NoCancelledSleeper`: this exits before publishing Blocked | `e14420b8861b` |
| `PublishBlocked` | `kernel_process_ext2_reader_park_with_position`, `kernel_process_block_would_miss`, `kernel_process_block_to_idle` | Guarded reader rechecks mutation and fatal state under the guard that publishes Blocked | Register save and stack selection -- irrelevant to `NoCancelledSleeper`: the property concerns the published state | `a1416c4ee719` |
| `Release` | `kernel_ext2_mutation_give` | End mutation before notifying waiters | Filesystem writes before release -- irrelevant to `NoReleasedSleeper`: these precede the admission opening | `690e637d392f` |
| `Wake` | `kernel_process_ext2_wake`, `scheduled_process_wake` | A mutation wake selects the Blocked guarded reader under the process-run guard | Waiters with other reasons -- irrelevant to `NoReleasedSleeper`: only the guarded reader is modeled | `73f77f87fd02` |
| `Fatal` | `kernel_process_signal_deliver_to`, `scheduled_process_wake` | Latch fatal state and wake a Blocked reader under the process-run guard | Disposition and mask selection -- irrelevant to `NoCancelledSleeper`: the action starts after selection of a terminating signal | `9bf4c5c5d264` |
| `FinishWait` | `kernel_process_ext2_reader_park_result` | On retry the caller observes cancellation before attempting admission again | Delivery to userspace -- irrelevant to `NoCancelledSleeper`: the reader has already stopped waiting | `2fd1546a7e14` |

## Ext2PollReader.tla -- a refused poll-mode reader on the drain writer's CPU (#1647)

One CPU, which changes hands only when its process blocks (the kernel is not
preemptible at EL1, #1626). A writer pinned to it holds the ext2 mutation
Blocked in Ext2ReaderDrain; a poll-mode reader (openat, close, stat, exec,
lseek) Running there is refused admission, and as the last reader its
refusal makes the writer Ready. The kernel before #1647 answered
WaitInterrupt, whose wfe and rerun never leave the CPU: variant `spin` loses
`WriterFinishes`. The fix publishes the reader Blocked in
Ext2ReaderAdmission on its rewound frame, rechecking the mutation under the
run lock, and the switch runs the writer. The model omits other CPUs, other
readers and signals.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `TryEnter` | `kernel_syscall_dispatch_action`, `kernel_ext2_read_enter` | A refused admission wakes the drain waiter as the last reader, then the poll path chooses Block (or, before #1647, WaitInterrupt) | Admission without a frame still answers WaitInterrupt -- irrelevant to `WriterFinishes`: only kernel-internal dispatch without an EL0 frame takes it | `0e9ad12ab810` |
| `WaitInterrupt` | `kernel_syscall_dispatch_action` | The pre-#1647 answer: wfe and rerun on the same CPU | Which interrupt ends the wfe -- irrelevant to `WriterFinishes`: none of them switches the CPU at EL1 | `da6bd8edeffd` |
| `PublishBlocked` | `kernel_syscall_block_choose`, `kernel_process_block_ext2_poll_reader`, `kernel_process_block_current`, `kernel_process_block_would_miss` | Rewind, recheck the mutation and publish Blocked under the run lock that also takes this CPU's next Ready process | Address-space activation and stack handoff -- irrelevant to `WriterFinishes`: a failed reservation retries the syscall, as TryEnter | `c236acf4644b` |
| `Schedule` | `kernel_process_next_ready` | An idle CPU starts a Ready process | Affinity to other CPUs -- irrelevant to `WriterFinishes`: the model has one CPU and pins both processes to it | `23fd1efd8e7a` |
| `Release` | `kernel_ext2_mutation_give` | End the mutation before waking its waiters | The drained mutation's filesystem work -- irrelevant to `WriterFinishes`: it precedes the release | `690e637d392f` |
| `Wake` | `kernel_process_ext2_wake`, `scheduled_process_wake` | The Ext2Mutation wake makes a Blocked Ext2ReaderAdmission waiter Ready | Waiters with other reasons -- irrelevant to `ReaderAdmitted`: only the poll reader is modeled | `73f77f87fd02` |

## Ext2DeferredReclaim.tla -- inode reclaim deferred by a retirement with no task (#1626)

Inode retirement that ends with no task (`ProcessRunningHere::Idle`) and
finds cleanup outstanding makes one checked try of the ext2 mutation: with
the lock free and no reader inside it drains at once, otherwise the batch
joins the inode retry queue. The idle loop's pass makes the same try while
the queue holds an entry, and is fair to the tick. One batch, one task
mutator that never drains the queue (the pessimistic case), one reader;
both take a bounded number of turns, standing for a system that eventually
quiesces. Variant `noidlepass` has no idle pass and loses `Reclaimed`: a
deferred batch left forever fails the check. The model omits I/O failure
(a failed retry rejoins the tail, as before #1626) and batches beyond one.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `OtherTake` | `ext2_mutation_take` | A task mutator holds the lock with the reader count drained | Its filesystem work and whether it drains the queue -- irrelevant to `Reclaimed`: the model assumes it never drains, the worst case | `a8a772fde4c2` |
| `OtherGive` | `kernel_ext2_mutation_give` | The lock is given back | Waking its waiters -- irrelevant to `Reclaimed`: the idle pass does not wait | `690e637d392f` |
| `ReaderEnter` | `ext2_read_admit` | A reader counts itself only while no mutation holds the lock | Refusal and retry -- irrelevant to `Reclaimed`: a refused reader holds nothing | `16c428aa23a8` |
| `ReaderLeave` | `ext2_read_leave` | The count drops | The last-reader wake -- irrelevant to `Reclaimed`: no-task takers never sleep | `bf9407c13528` |
| `Finish` | `syscall_finish_inode_retirement_without_current`, `kernel_ext2_reclaim_without_task`, `syscall_reclaim_try_take`, `ext2_inode_cleanup_defer` | One checked try; drain when it wins, else defer the batch to the retry queue's tail | The list splice -- irrelevant to `Reclaimed`: the queue keeps every entry in order | `08af8e4b281d` |
| `IdlePass` | `kernel_ext2_reclaim_idle_pass`, `ext2_inode_retry_pending`, `ext2_inode_reclaim_retry_batch` | While the queue is non-empty, one checked try per pass, and a batch drained when it wins | The batch size bound -- irrelevant to `Reclaimed`: a full batch leaves the queue non-empty, so the next pass takes the rest | `b24c50c1e405` |

## TerminalSettingsWake.tla -- a settings change racing a UART reader's block (#667)

One reader finds a partial line queued in canonical mode and decides to
block on UartRx. One settings commit switches to raw mode, which makes that
line readable without a new RX interrupt. The commit installs the mode,
asks `terminal_rx_pending` and wakes Blocked UartRx readers in one
process-run guard section; the reader rechecks `terminal_rx_pending`, which
reads the installed mode, in the guard section that publishes Blocked. That
reader section is two actions joined by `held`, so that the unlocked variant
can place a guard-free commit inside it. The norecheck variant drops the
reader's recheck; the unlocked variant runs the commit outside the guard.
Both reach a Blocked reader beside a readable line with no wake left. The
model omits RX interrupts, several readers, raw-to-canonical changes, the
scalar internal waiter and signals.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Decide` | `syscall_io_action` | The read finds nothing readable and installs a UartRx wait | Delivery-mode bookkeeping -- irrelevant to `NoLostWakeup`: it only selects Read delivery for the modeled reader | `9f6c75cf4d98` |
| `Recheck` | `kernel_process_block_current`, `kernel_process_block_reserved`, `kernel_process_block_to_idle`, `kernel_process_block_would_miss`, `terminal_rx_pending` | Take the run guard and recheck mode-aware readability before Blocked publication | Successor selection and activation -- irrelevant to `NoLostWakeup`: their Retry exits leave the reader runnable | `541df12ec243` |
| `Publish` | `kernel_process_block_reserved`, `kernel_process_block_to_idle` | Publish Blocked and release the guard taken by `Recheck` | Register save and stack switch -- irrelevant to `NoLostWakeup`: the property concerns the published state | `dfcd293633a0` |
| `Commit` | `syscall_terminal_settings_commit`, `terminal_settings_install`, `terminal_rx_pending`, `kernel_process_terminal_settings_wake` | Install raw mode, check readability and wake a Blocked Read-delivery UartRx reader in one guard section | TX wake and workload notes -- irrelevant to `NoLostWakeup`: they change no reader state; who polls for input -- modelled elsewhere: `WaitQueue.Walk` | `dd155a39c893` |
| `Retry` | `kernel_process_terminal_settings_wake` | A woken or refused reader reruns its read | User delivery -- irrelevant to `NoLostWakeup`: a rerun reader is not Blocked | `77bf0ba13e66` |

## WaitQueue.tla -- register, recheck, sleep, wake on a wait queue (#1957)

The order a poller follows with `kernel/lib/wait_queue.tkb`, Linux's
poll_table shape (`fs/select.c`: `poll_wait`, `do_poll`, `pollwake`,
`poll_schedule_timeout`). One waiter polls one record for `ROUNDS` = 2
rounds. A round adds the waiter's entry to the record's head under the
record lock and clears its triggered flag, checks the condition, and
publishes Blocked under the run lock unless a walk already set triggered,
in which case it checks again; a woken waiter checks again too. A ready
check consumes the condition and removes the entry. A source makes the
condition true (`EVENTS` = 3) and walks the head in a later action: a
Blocked waiter becomes runnable, a Running one gets triggered. Another
reader may consume the condition first, so a woken waiter can sleep again
on the same entry, which is why a walk wakes every entry each time.

`RECHECK = FALSE` sleeps straight after registering, without asking the
condition: an event whose walk ran before the entry existed is never seen,
and the waiter sleeps beside a true condition (`norecheck` breaks
`NoLostWakeup` in four steps: Event, Walk, Register, Sleep). The model
leaves out several waiters and records (a walk wakes each entry on its own,
so one entry carries the window), a full head (the poller keeps ppoll's
per-tick rerun), and timeouts and signals (they end a sleep early, never
late).

Slice 2b (ppoll's interruptible in-place sleep, `ProcessWaitReason::PollTable`)
adds signals and the tick. A signal is raised at any time (`SIGNALS` = 1):
under the run lock it becomes pending and wakes a waiter Blocked on
PollTable; a Running waiter must see it at its Blocked publication or its
next check. A check that finds the condition false and a signal pending
ends the round interrupted (EINTR), after removing the entry; a ready
condition beats a pending signal. Every tick wakes a Blocked waiter.
`SIGRECHECK = FALSE` publishes Blocked without asking for a pending signal
(`nosigrecheck` breaks `NoSleepWithSignal` in four steps: Register, Check,
Raise, Sleep). Timeouts are still left out: the deadline is checked on
every tick's wake, so it ends a sleep early or on time, never late.

Pipes (`kernel/kernel/pipe.tkb`'s `poll_head`), TCP connections, listeners
among them (`kernel/net/tcp.tkb`'s), and the terminal
(`kernel/drivers/serial/terminal_state.tkb`'s `terminal_pollers`) are the wake
sources. A connection's walk is made by the release that publishes a change,
under its lock. The terminal's lock is the run lock itself: input, and new
settings that make input readable, change the ring and walk in one hold, which
is the model with no step between Event and Walk. Output drains under the
console lock, and the walk comes after, as the model has it. The waiter looks
after it has let go of the run lock, so an event may come between its entry and
its look; its walk then finds the entry.
The kernel registers per pass (register, check, sleep, remove, scan again),
where the model's waiter keeps its entry across a woken round's recheck;
the order inside a pass is the model's.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Register` | `kernel_process_current_poll_begin`, `syscall_ppoll_register`, `syscall_ppoll_register_terminal`, `pipe_poll_register`, `tcp_connection_poll_add`, `terminal_poll_add`, `poll_table_add`, `wait_queue_add` | triggered cleared under the run lock before the pass's scan, then the entry added under the record's lock | the scan before the registration -- irrelevant to `NoLostWakeup`: an event after the clear is seen by that scan, or by Check's look under the pipe lock after the add, or is followed by a walk that finds the entry; a full table or head -- irrelevant to `NoLostWakeup`: the descriptor is not registered and every tick wakes the sleeper (`Tick`) | `08a695dda94b` |
| `Check` | `syscall_ppoll_register`, `syscall_ppoll_register_terminal`, `syscall_terminal_poll_bits`, `syscall_pipe_poll_mask_owned`, `syscall_ppoll_in_place`, `syscall_ppoll_dispatch`, `kernel_process_current_poll_signal_pending` | the pipe's mask under the same hold as the add, the terminal's after it; a ready set returns its count before a pending signal is looked at, then a pending signal returns EINTR | the other descriptors of the set -- irrelevant to `NoLostWakeup`: each registered pipe is its own head and walk, and one waiter on one head carries the window | `e9005d95a483` |
| `Sleep` | `kernel_process_poll_park`, `kernel_process_ext2_limited_park`, `kernel_process_block_to_idle`, `kernel_process_block_would_miss`, `process_poll_signal_of` | the Blocked publication under the run lock unless poll_triggered or (SIGRECHECK) a pending signal the poll's mask lets through | the departure to idle and the landing -- modelled elsewhere: `StackOwnership.Nap` | `3e6f31e1ac7c` |
| `Finish` | `pipe_poll_unregister`, `tcp_connection_poll_remove`, `terminal_poll_remove`, `poll_table_remove`, `poll_table_forget`, `poll_table_end` | every entry removed under its pipe's lock before the call returns or scans again | a pipe freed during the sleep -- irrelevant to `BlockedRegistered`: its head went with it and the waiter is no longer Blocked when it removes | `69d9e2108df2` |
| `Event` | `pipe_produce`, `pipe_consume`, `pipe_end_mark`, `terminal_state_edit`, `terminal_settings_install` | the change under the record's lock; its walk is owed | the byte counts -- irrelevant to `NoLostWakeup`: any change makes the condition true or is followed by the walk | `5c7a42e92997` |
| `Walk` | `pipe_put_changed`, `tcp_connection_release_due`, `kernel_process_terminal_poll_wake`, `terminal_poll_wake_from`, `wait_queue_wake_from`, `kernel_process_poll_wake`, `kernel_process_poll_wake_locked`, `scheduled_process_wake` | under the record's lock each entry; under the run lock a Blocked PollTable waiter becomes Ready, a Running one gets poll_triggered | a stale tag (a slot reused since) -- irrelevant to `NoLostWakeup`: it only adds a spurious look | `5f21cd540098` |
| `Raise` | `kernel_process_signal_deliver_to`, `scheduled_process_blocked_take`, `scheduled_process_wake` | under the run lock the signal becomes pending; a waiter Blocked on PollTable is woken without touching its frame | the handler and the mask swap -- modelled elsewhere: `SignalDelivery.HandlerReturn` | `0cf50f3c76db` |
| `Tick` | `kernel_process_tick_wake_due_of`, `kernel_process_tick_wake_one`, `kernel_process_tick_wake_scan` | every tick wakes a Blocked PollTable waiter, which checks again | the deadline -- irrelevant to `NoSleepWithSignal`: the waiter checks it after each wake and it only ends a sleep | `911fd2221034` |

Properties:

- `NoLostWakeup`: the waiter is never Blocked while the condition holds and
  no walk is still owed.
- `BlockedRegistered`: a Blocked waiter has its entry in the head.
- `NoSleepWithSignal`: the waiter is never Blocked with a signal pending.

## FdCall.tla -- a call on an open file whose number changes (#2612)

A system call asks an open file several things: is it a file, which inode,
where is its position. The threads of its process share the descriptor table,
so another of them may close the number, or `dup3` another file over it,
between any two steps. A call resolves the number once, in one hold of the
table, and takes there what keeps the file until its end.

Two files, one call with two questions, and a second thread that closes and
replaces the number the call was given and closes the other one, releasing
each old reference after its hold, and copying again only when its last
copy's reference is gone (which keeps the states finite). `Safety` is `OneFile` (every answer comes
from the file the lookup found), `FreeOk` (no record is freed that a
reference or a hold still names) and `NoLeak` (once the call is done, a record
without a descriptor reference is freed).

- `fixed` holds `Safety`.
- `perlookup`: each question looks the number up, as before #2612; violates
  `OneFile`.
- `pinlater`: the lookup and the hold are two steps; violates `OneFile`, the
  call that found a file answering that it is not open.
- `nohold`: one lookup and no hold; violates `OneFile`.
- `killkeeps`: a killed call ends without giving its hold back; violates
  `NoLeak`. Takibi refuses this one: the held file is linear.

Left out: the position's own lock and the value of the position, which
`Ext2KeyedWait.tla` and the file's operations cover; a second caller, whose
hold is one more count of the same kind; and pipes, sockets and terminals,
which the call does not hold.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Close` | `unified_fd_close_in` | one hold takes the entry out; the reference is released after it | the record locks the close drops -- irrelevant to `OneFile`: they name no record a call reads | `cf4c83cb879f` |
| `Replace` | `unified_fd_replace`, `fd_replace_in` | the new reference and the entry are one hold, the old file released after it | the refusals (a bad or reserved number, no memory, a full count) -- irrelevant to `Safety`: nothing changes | `1950a6dbd787` |
| `Release` | `unified_object_free_in`, `ext2_file_position_close_in` | the last reference detaches the record, and frees it when no operation or pin is left | the object's other resources (a listener, a pipe's end) -- irrelevant to `FreeOk`: a call holds neither | `fbc0004e12c2` |
| `Resolve`, `Look`, `Pin` | `unified_call_file`, `fd_call_file_in`, `ext2_ofd_hold` | the entry is read and the operation counted, or the pin taken, under one hold of the table | kinds that hold nothing -- irrelevant to `OneFile`: their one lookup is their whole answer; a full operation count -- irrelevant to `Safety`: the call ends before it asks | `ac5d06eec463` |
| `AskFirst`, `AskSecond`, `LookFirst`, `LookSecond` | `ext2_position_operation_snapshot`, `unified_call_object_offset`, `unified_call_object_offset_set` | a question reads the held record, never the number | the user copies and the file data -- irrelevant to `OneFile`: they are asked of the same record | `c2eb69a115eb` |
| `End`, `Kill` | `unified_call_file_end`, `unified_call_position_end`, `unified_call_object_end`, `ext2_ofd_hold_open`, `ext2_position_operation_end_in` | the hold is given back once, and the last one frees a detached record | the inode's reclaim, which the last give-back queues -- irrelevant to `NoLeak`: `Ext2DeferredReclaim.tla` covers the queue | `568d15354e9f` |

## EpollWait.tla -- a wait on an epoll instance (#2381)

Two wait queues in a row, Linux's `ep_poll_callback` and `ep_poll`
(`fs/eventpoll.c`). The instance has an entry on the queue of the record that an
item watches, which stays between the calls; the waiter has one on the
instance's queue for the call. A look at the item makes sure of the entry and
then reads the record. A pass looks, registers, looks again and sleeps. A change
of the record walks its queue, and the instance's entry there walks the
instance's queue. Another thread adds the item at any time, ready or not.

`WATCHFIRST = FALSE` reads before it makes sure of the entry (`lookfirst`),
`RECHECK = FALSE` sleeps straight after registering (`norecheck`), and
`NOTIFY = FALSE` adds an item without a walk (`nonotify`). Each leaves the
waiter Blocked beside a ready item. The sleep itself, with its signals, deadline
and tick, is `ppoll`'s, and `WaitQueue.tla` has it. An item of the terminal is
not this model's: the instance has no entry on the terminal's queues, the waiter
has one itself, and looks at the terminal after it, which is `WaitQueue.tla`
too. Its `Add` is this model's: the walk makes the waiter look, and so register.

| Action | Kernel function it abstracts | What is kept | What is dropped, and why that is safe | Reviewed |
| --- | --- | --- | --- | --- |
| `Begin` | `kernel_process_current_poll_begin`, `syscall_ppoll_in_place` | triggered cleared before the pass's first look | nothing | `be9624db423e` |
| `Watch` | `syscall_epoll_item_bits`, `epoll_watch_move`, `pipe_watch_add`, `tcp_connection_watch_add`, `wait_queue_watch_add` | the entry added under the record's lock, and kept while the record is the same | a full queue -- irrelevant to `NoLostWakeup`: every tick wakes the sleeper | `d8fc216a7291` |
| `Look` | `syscall_epoll_item_bits`, `syscall_poll_records_bits`, `syscall_epoll_scan`, `syscall_epoll_ready` | the record's published state, read after the entry is there | the other items -- irrelevant to `NoLostWakeup`: each has its own entry and its own look in the same pass | `c66a52eea32f` |
| `Decide` | `syscall_ppoll_in_place`, `syscall_ppoll_register` | a ready item ends the pass; otherwise it registers, or after the second look sleeps | nothing | `f6c79fc80320` |
| `Register` | `syscall_ppoll_register`, `epoll_poll_add` | the waiter's entry on the instance's queue under `epoll_wait_lock`, before the second look | a full table or queue -- irrelevant to `NoLostWakeup`: every tick wakes the sleeper | `4ed035f6e3d8` |
| `Sleep` | `kernel_process_poll_park`, `kernel_process_block_would_miss` | Blocked under the run lock unless a walk has set poll_triggered | signals and the deadline -- modelled elsewhere: `WaitQueue.Sleep` | `472b1849c4e4` |
| `Report` | `syscall_epoll_scan` | the item stays, so that a condition that was not consumed is found again | EPOLLONESHOT -- irrelevant to `NoLostWakeup`: the item asks for nothing until EPOLL_CTL_MOD, which walks as `Add` does | `b5b8a3719a20` |
| `Event` | `pipe_produce`, `pipe_consume`, `pipe_end_mark`, `pipe_shut_mark` | the change under the record's lock; its walk is owed | the byte counts -- irrelevant to `NoLostWakeup`: any change makes the condition true or is followed by the walk | `593cfb5e25a8` |
| `WalkRecord` | `pipe_put_changed`, `tcp_connection_release_due`, `epoll_waiter_wake` | every entry of the record's queue under its lock | a task's own entry -- modelled elsewhere: `WaitQueue.Walk` | `7cd858c4fa3e` |
| `WalkInstance` | `epoll_notify`, `kernel_process_poll_wake`, `kernel_process_poll_wake_locked` | every entry of the instance's queue; a Blocked waiter becomes Ready, a Running one gets poll_triggered | an instance that was closed -- irrelevant to `NoLostWakeup`: its waiters were woken by the close | `1a7d7f58992b` |
| `Add` | `syscall_epoll_ctl`, `syscall_epoll_change` | the item added under the instance's lock, then the walk | EPOLL_CTL_DEL -- irrelevant to `NoLostWakeup`: it only takes a reason to wake away | `1f09b90b9a1b` |

Properties:

- `NoLostWakeup`: the waiter is never Blocked while the item's condition holds
  and no walk is owed.
- `BlockedRegistered`: a Blocked waiter has its entry on the instance's queue.
