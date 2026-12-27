# Frame-free in-kernel sleep (GitHub issue #1586)

Design note only; no kernel or compiler code changes. It inventories the
callers that still spin in `task_mutex_acquire_frameless`, lays out the ways
a task could sleep in the kernel without being handed an EL0 frame, and ends
with a recommendation and the decisions the maintainer must take.

Base: `cf9567949` (#638 R2 rebased on origin/main `f8646c028`, plus #1599).
Measurements are from the production QEMU and RPi5 objects of that commit
(`kernel/build/{qemu,rpi5}/main.o` and their `main.o.facts`), 2026-12-10.

## 1. What exists today

The premise in the issue text ("a task parks on its own kernel stack, as in
Linux") is closer than it reads. Three facts shape every option below.

**Every process already has its own kernel stack, and the kernel already
switches on it.** A process owns a 16 KiB stack (`KERNEL_STACK_PAGES` = 4)
inside a 32 KiB virtual run with seven backed pages (28 KiB physical: the
stack plus three poison pages). `arm64_ordinary_context_save` in
`kernel/arch/arm64/kernel/user_entry.S` pushes the AAPCS64 callee-saved set
(x19-x30, d8-d15, FPCR/FPSR; 176 bytes), stores the resulting SP in the
record's `ordinary_save` word, and branches to the successor or to idle.
`arm64_ordinary_context_resume` reverses it and returns into the parked
function. This is the same shape as Linux's `cpu_switch_to` and the BSDs'
`cpu_switch`/`cpu_switchto`. `kernel_process_ext2_ordinary_park` and its
wrappers (`kernel_process_task_mutex_park`, the ext2 keyed, reader and drain
parks) use it: they return `RetryAcquire` in place, on the same stack, with
the caller's locals intact.

**There are two wait styles.** A syscall-level event wait returns
`SyscallAction::Block` or `WaitInterrupt`; the handler has already returned,
the EL0 frame is parked, and the syscall is run again from the top when the
event arrives (the restart, or "interrupt model", style). A lock wait uses
the ordinary park above and resumes in place (the "process model" style).
#1586 is about the second style only.

**What the ordinary park demands of its caller is a type-level contract, not
a mechanism.** Its signature needs two things most callers cannot supply:

1. `frame: borrow FrameRef[process, ExceptionLevel::El0]`. The park uses it
   for three things: `kernel_process_ext2_save_address` checks that SP is
   below the frame and that the frame lies on the current process's stack;
   `kernel_process_block_to_idle` stores its address in `saved_frame` so a
   signal delivery or DDB can find the parked EL0 frame; and the landing
   passes it to `kernel_process_stack_switch_take`. None of these needs the
   caller's copy: a task that entered from EL0 has its frame at the canonical
   slot at the top of its own stack
   (`bottom + KERNEL_PROCESS_STACK_SIZE - KERNEL_STACK_TOP_RESERVE -
   EXC_CONTEXT_SIZE`), which the syscall-return switch already checks.
2. `original: ProcessWaitIdentity`, minted by `kernel_process_ext2_wait_begin`,
   which *sinks* the caller's linear `ProcessCurrent`. The park changes the
   CPU's logical current, so it carries `changes_witness_ProcessCurrent`, and
   the checker rejects that call while any `ProcessCurrent` binding is live
   anywhere up the stack. A function that only borrows the witness cannot
   end its caller's binding, so it cannot park.

So a dispatch-level route that owns both (TCP's `syscall_connected_parked`,
ext2's mutation take, the pipe's `syscall_pipe_parked`) can park, and
everything below a `borrow ProcessCurrent`, or with no witness parameter at
all, spins. A park that finds no stack of the task's own to save on (the
boot thread, pid 0, stands on the boot stack; idle has no task) already
answers `NoOrdinaryStack`, and the adaptive acquire then spins until the
word is free (maintainer D26 E2 (a); `TaskMutexAdaptive.tla`, variants
`fallback` and `flagfallback`).

`kernel/CONCURRENCY.md` ("ProcessRecord pointer lifetimes") already records
the debt: "Kernel preemption must preserve or revise this boundary before a
witness can survive suspension or migration." The EL1 preemption window of
#638 stage 8 suspends a task in the middle of a syscall with its
`ProcessCurrent` live, and the #638 R6 flip makes that general. The witness
question of #1586 and of R6 is the same question.

## 2. Inventory of frameless callers

Rows of `scripts/allowed_callers.tsv` that cite #1586. "Depth" is the
deepest static path from `kernel_syscall_dispatch` down to and including the
wrapper, from `.stack_sizes` summed over the compiler's direct-call graph
(the method of `scripts/buildcheck_stack_depth.py`: indirect calls, assembly
and recursion are not measured, so it is a lower bound). QEMU and RPi5 agree
unless two numbers are given. "Guards on the chain" is the union, over every
call chain reaching the wrapper, of lock guards live at a call site
(`heldguards.tsv`); it over-approximates what one chain holds.

| Wrapper (lock) | Callers with a task | What they are handed | Guards on the chain | Depth | Callers with no task |
|---|---|---|---|---|---|
| `pipe_lock` via `pipe_take` | `syscall_pipe_read`, `_write`, `_poll_wait` (no-frame fallback of `syscall_pipe_parked`), `syscall_pipe_readv`, `_writev`; `pipe_end_close` (close, exit, exec close-on-exec, failed clone undo) | borrowed current, no frame; `pipe_end_close`: neither | a pipe pin; `TcpConnectionOwner` (rank 30) on the descriptor-close chain | 1856 | boot probes entering dispatch with `NoFrame` |
| `tcp_connection_take` | `syscall_read_connected`, `syscall_write_connected` (no-frame arm), `kernel_connected_descriptor_close`, `kernel_connected_transport_release` | borrowed current or none, no frame | a connection pin | 1504 | `syscall_vectored_*_probe`, `tcp_connection_pool_probe`, `tcp_connection_free_first_live`, `tcp_pin_cost_evidence`, `tcp_pool_cost_*` |
| `tcp_connection_open_slot` | `tcp_connection_alloc` (accept) | none | none of its own; never waits (the slot is unpublished) | 864 / 640 | pool and chain probes |
| `ext2_mutation_take` | `syscall_ext2_write_locked` (writev segment, no-frame write), `kernel_syscall_dispatch_action`'s mutating arm, `syscall_finish_inode_retirement_without_current` | borrowed current or none; dispatch holds a `MaybeFrame` | none | 1392 | `kernel_ext2_fixture_run`, `ext2_mutation_contention_probe`, `_probe_mutator`, `_probe_overlap` |
| `ext2_mutation_take_without_readers_unchecked` | none | - | none | - | the two contention probes |
| `block_device_take_unaccounted` (also through `block_device_take`) | every ext2 read and write below the filesystem (`block_read_device`, `block_run_read`, `block_write_device`, fault arm/disarm), `virtio_net_tx_ring` (every TCP transmit on QEMU) | neither; 249 functions lie between a task entry and this wrapper and 75 of them take a `ProcessCurrent` | `Ext2MutationGuard` (20), `Ext2InodeGuard` (19), `Ext2PositionGuard` (18), `TcpConnectionOwner` (30), `InitOnceGuard` (30); also `Ext2Slot`, `BlockSlot`, `SyscallSlot` scratch tokens | 5744 / 5760 (child exec loading an image page) | boot mount, `virtio_block_device_ext2`, `net_init`, RPi5 USB provisioning |
| `init_once_begin` | none (unreachable from `kernel_syscall_dispatch`) | - | none | - | `net_init` (boot), `init_once_probe_locked_attempt` |
| `kernel_log_snapshot_take` | `syscall_syslog_with` | borrowed current, no frame (dispatch has one) | none | 576 | `log_storm_trace_probe` |

Counts: 278 functions lie on some path from a task entry
(`kernel_syscall_dispatch`, `kernel_el0_fault_dispatch`) to one of the
wrappers; 87 of them take a `ProcessCurrent` today.

IRQ and preemption state at the wait points. Every wrapper declares
`may_block`, so the compiler already proves that none is reached from an
`interrupt`, `exception`, `nmi` or `debug_stopped` root, inside a
`preempt_off` region, or while a linear `PreemptOff` span (and so any
`SpinLock` guard) is live. A throwaway probe on a scratch branch
(`scratch-1586-probe`, commit `41e16a346`) added `requires_irq_unmasked` to
`task_mutex_acquire_frameless` and compiled the QEMU kernel: 87 call sites
were refused, every one for a live lock guard (71 `Ext2MutationGuard`, 11
`TcpConnectionOwner`, 4 `Ext2PositionGuard`, 1 `InitOnceGuard`), and none for
a bare interrupt mask or an interrupt root. So on QEMU no frameless wait is
reached with IRQs masked, and the only thing held at one is a lock of the
non-masking classes. The same probe on RPi5 was stopped for a land and is
owed (stage 0).

Other waits in the same functions, not TaskMutex acquires and so not in the
row, that spin for the same reason: `ext2_mutation_wait_for_readers` (inside
`ext2_mutation_take`, the site of one of the remaining
`static_assert(KERNEL_PREEMPTIBLE == 0)`), and the scratch slot pool acquires
(`RECORDED slot pool wait:`).

Stack room. A park costs the caller 176 bytes of saved context plus the
frames of the park and landing code beneath the acquire:
`task_mutex_acquire` down through `kernel_process_ext2_ordinary_park` and
the landing's deferred reap (`kernel_process_stack_switch_take` >
`kernel_process_reap_zombie` > ...) is 3408 bytes. From the deepest wait
point that is 5760 + 3408 = 9168 bytes of the 15552 below the EL0 frame, so
the production images have about 6.3 KiB to spare before an EL1 interrupt
frame (816 bytes) is counted. The debug images were not measured: their
deepest path overall is 14240 (QEMU) and 14336 (RPi5) bytes against 9728 and
9696 for production, so the same sum scaled by that ratio is about 13.5 KiB.
That is under the limit but close enough that stage 0 must measure it, and
it is the reason section 7 moves the deferred reap out of the landing.

## 3. Reference systems

- **Linux.** `mutex_lock` is callable from any process context. Fast path:
  compare-exchange `current` into `owner`. Slow path: spin while
  `owner->on_cpu` (optimistic spinning), else set `MUTEX_FLAG_WAITERS`,
  queue on the mutex's wait list, and call `schedule()` in
  `TASK_UNINTERRUPTIBLE` (`mutex_lock_killable` and `_interruptible` are the
  variants a signal ends). `schedule()` saves callee-saved registers into
  `task->thread.cpu_context` and switches stacks (`cpu_switch_to`); each task
  has a 16 KiB kernel stack on arm64, and `task_pt_regs(current)` finds the
  user frame at a fixed offset from the stack top, so no caller passes
  either. Who may sleep where is a run-time check: `might_sleep()`,
  `CONFIG_DEBUG_ATOMIC_SLEEP`, lockdep. Mutexes may be held across a sleep;
  spinlocks may not.
- **FreeBSD and NetBSD.** `mi_switch()` calls `cpu_switch`/`cpu_switchto`,
  which save the callee-saved set in the PCB; the trap frame is `td_frame`,
  recorded at kernel entry. FreeBSD `mtx` and NetBSD `mutex(9)` are adaptive
  in the same way (spin while the owner runs, otherwise block on a
  turnstile); sleepable locks (`sx`, `rwlock`) may be held across a sleep and
  non-sleepable ones may not, which `WITNESS` and `LOCKDEBUG` check at run
  time. Kernel stacks are per thread (four pages on arm64).
- **Mach / XNU continuations, and the interrupt model.**
  `thread_block(continuation)` discards the kernel stack and resumes in a
  named function with explicitly saved state (Draves et al., SOSP 1991).
  Fluke (Ford et al., OSDI 1999) compares that "interrupt model", one kernel
  stack per CPU and restartable system calls, with the process model above.
  Takibi's `SyscallAction::Block` is the interrupt model's restart; its
  reserved 192-byte close continuation (#1481) is a Mach-style continuation.

## 4. Options

### Option A: sleep in place on the task's stack (Linux `schedule()`, BSD `mi_switch`)

Generalise the ordinary park so it needs neither argument. The sleep
primitive finds its task the way Linux finds `current`: it reads this CPU's
current process and stack owner inside the `preempt_off` region it already
opens, derives the EL0 frame address from the canonical slot, registers the
wait key, sets WAITERS, and departs with the existing 176-byte save. The
landing validates, as today, that the task that returned is the one that
left, and fail-stops otherwise. A caller with no task or no stack of its own
gets the existing `NoOrdinaryStack` answer and spins.

`task_mutex_acquire(m)` then has one signature for every caller, and each
wrapper in section 2 calls it instead of the frameless entry.

- **Static checking kept.** `may_block` still rejects a sleep from an
  interrupt, exception, NMI or debug-stop root, inside `preempt_off`, and
  under a `PreemptOff` span, so "sleeping in atomic context" and "sleeping
  under a `SpinLock`" stay compile errors where Linux has `might_sleep()`.
  The lock-rank check still rejects a sleeping acquire under a masking
  `Mutex` (ranks 40 and up) and any out-of-order nesting. Linear guards still
  force every lock taken to be released on every path, including the paths
  that resume after a sleep.
- **Static checking that changes.** (1) The witness rule: a `ProcessCurrent`
  must be allowed to stay live across a sleep that returns as the same task
  (decision D2). (2) What may be held across a sleep becomes a real
  question, because more is: the lock guards of section 2, pool pins, and
  scratch slots. The compiler already emits the facts (`heldguards.tsv`); a
  build check can list every guard type live across a reachable sleep and
  refuse a type that is not on a reviewed list (decision D4 covers the
  slots). (3) Whether a given call sleeps or spins is decided at run time by
  whether the CPU has a current task standing on its own stack. That is a
  liveness and cost property, not a safety one, and it is the one thing this
  option does not put in a signature (decision D3).
- **Memory.** No new per-task memory: the stacks exist (28 KiB physical per
  process) and the save area is 176 bytes on the sleeper's own stack. The
  process record and the lock word do not grow. Text grows by the general
  park and shrinks by the dispatch-level parked routes once they are
  redundant; the space checkpoint needs a new review either way. Stack depth
  is the real budget: section 2's 9168 of 15552 bytes on production, debug
  unmeasured.
- **#638 R6.** Removes R2's remainder: after the flip a frameless waiter
  whose holder was preempted spins until a tick switches the holder back in,
  which is live but slow and is what five remaining
  `static_assert(KERNEL_PREEMPTIBLE == 0)` sites record. With every task
  caller naming its owner tag, a waiter can also tell whether the holder
  runs (today a frameless holder writes tag 0 and is always spun on). R6
  needs the witness revision of D2 regardless, for involuntary suspension.
  The sleep keeps the existing rule that the preempt count is zero at a
  blocking leaf, and adds no preempt-off or IRQ-off region: registration
  uses the run-lock section the ordinary park already has, and the depart
  leaf already masks across the save.
- **RV32.** The only arch-specific parts are the save/resume leaf (ra, sp,
  s0-s11: 13 words, 52 bytes, plus fs0-fs11 with F/D) and the trap-frame
  size in the canonical-slot formula. Removing `FrameRef[_, El0]` from wait
  signatures takes an arm64-named type out of arch-neutral callers, which
  helps #1561. The lock word needs two flag bits below the owner tag; a
  process slot is word-aligned on RV32 too.
- **Linux compatibility.** Matches Linux's observable behaviour for a mutex
  wait: the task is off the run queue and uses no CPU time (today a spinning
  waiter accrues system time), signals stay pending until the lock is taken
  (uninterruptible), and a wait may happen at any depth of a syscall rather
  than only at its entry. It also makes Linux-shaped in-place *event* waits
  possible later (D8).
- **Model work.** `TaskMutexAdaptive.tla`: add a waiter that holds another
  lock while parked and a holder of two locks (the wake is broadcast under
  the owner tag, so a waiter of the holder's other lock must re-park, not
  enter); keep the fallback variants for the no-task case; planted control:
  a release that wakes only the first lock's waiters. `StackOwnership.tla`:
  the park is the existing ordinary-continuation action from a new set of
  functions; review and restamp the map rows, and add the frame-free park to
  the trace replay (moved to #1626: the window needs a TaskMutex holder
  preempted in the EL1 real window, so a waiter parks with reason 15). `SlotPool.tla`: holders that sleep (D4). `SignalDelivery`
  and `Wait4Block`: review that a task Blocked for `TaskMutex` is never
  woken by a signal or a child's exit. None of this needs a new model file.

### Option B: continuation passing (today's dispatch routes, extended)

Keep the park signature and bring the frame and the owned witness to every
wait point: each function between dispatch and a lock takes `current` by
ownership and returns it (or a `ProcessRunningHere` it must re-match), and
takes the frame. This is D31 (B) carried through all seven families.

- **Static checking.** The strongest of the three on one axis: everything
  that survives the sleep is an explicit value in a signature, and no
  witness is live across it, so no new checker rule is needed. It gives
  nothing more on what is *held* across the sleep (guards live in callers
  are equally invisible to the park in A and B).
- **Cost.** 191 of the 278 functions on task paths take no `ProcessCurrent`
  today and would gain an owned parameter and a result arm; 174 of them are
  the ext2 and block layers below the filesystem, which are also reached
  from boot and from probes with no task, so each needs a second calling
  convention or a "no task" variant of the parameter. Every resumed call
  must handle `ProcessRunningHere::Idle`, a branch the landing check makes
  unreachable.
- **Memory.** Same as A (it still parks on the stack).
- **R6.** Does not help: involuntary preemption suspends a task between any
  two instructions with whatever witnesses are live, so the "no witness
  across a suspension" rule this option preserves stops being true anyway.
- **RV32.** Spreads `FrameRef[_, El0]` through arch-neutral code.
- **Linux compatibility.** Same observable behaviour as A where it parks.
- **Models.** Unchanged from today's, restamped per converted function.

A purer form, giving up per-task stacks for per-CPU ones and making every
wait a restart or a named continuation (the interrupt model), would save
28 KiB per process and make everything held across a wait a typed value.
It is not proposed: it would rewrite every blocking path, a lock wait in the
middle of an ext2 mutation cannot be restarted from the syscall's top, and a
preempted task under R6 needs a saved kernel stack whatever the wait style.

### Option C: hybrid

A for lock waits, restart (`SyscallAction::Block`) kept for syscall-level
event waits, which is in effect what the kernel is after A lands and before
any event wait is moved. The reserved close continuation of #1481 stays for
the one path that must not need stack at the park (the selected EL0
terminating reap). The choice inside C is only how far, and when, event
waits follow (D8).

## 5. Recommendation

Option A, staged as section 7, which leaves the kernel at C until D8 is
decided. Reasons, against the maintainer's standing criteria:

- Static strength. A keeps every existing compile-time rule about where a
  sleep may happen and adds one about what may be held. B's extra
  explicitness guards a property (no witness across a suspension) that R6
  removes. The one new trusted statement in A, "the park returns as the same
  task", is already enforced at run time by the landing's fail-stop and
  checked by `StackOwnership.tla`; it should be stated once, at the
  primitive, instead of re-derived by a `Running`/`Idle` match at every
  caller.
- Linux compatibility. A is Linux's structure (`current`, `task_pt_regs`,
  `schedule()` from any process context) with Linux's observable behaviour.
- No new preempt-off or IRQ-off region.
- Cost. No per-task memory, about 190 fewer signature changes than B, and
  the three dispatch-level parked routes can later be deleted instead of
  multiplied.

## 6. Decisions for the maintainer

**D1. Mechanism.** (A) sleep in place, task found from the CPU -
recommended. (B) thread the frame and owned witness to every wait point.
(C) is A now with event waits left on the restart style; see D8.

**D2. How a `ProcessCurrent` survives a sleep.** Today any live witness
blocks a call that carries `changes_witness_ProcessCurrent`.
- (a) A checker-only word on the sleep primitive, for example
  `preserves_witness_ProcessCurrent`: the function's body may reach
  context-changing leaves, but it promises to return in the same logical
  context, so its callers inherit no context-change summary. Bad program
  still rejected: any call that really replaces the current (exit, exec
  commit, clone install, the idle departure itself) while a witness is live.
  What becomes trusted: that the one primitive returns as the same task
  (landing fail-stop plus `StackOwnership.tla`); `allowed_callers.tsv`
  confines the word to that function. Annotation cost: one line. Loans
  derived from the witness (record pointers) may then cross a sleep; the
  record cannot be reaped while its task is Blocked (only the task itself
  exits), and R6 has to accept the same for preemption. Recommended. This
  is a compiler change and needs the maintainer's go-ahead as such.
- (b) No compiler change: every function on a sleeping path takes the
  witness by ownership and returns it (Option B's churn, for the witness
  only).
- (c) Remove `changes_witness_ProcessCurrent` from the park path and rely
  on the run-time check alone. Weakest; not recommended.

**D3. How a caller is known to have a task.**
- (a) Dynamic, as Linux: the primitive asks the CPU; no task or no own
  stack means spin (the modelled fallback). The frameless row shrinks to
  entries that can only run without a task. Recommended, with a
  `RECORDED task mutex spin without task:` count so a lane shows whether a
  task ever takes the fallback.
- (b) Static: the acquire takes `borrow ProcessCurrent`, and no-task callers
  use a separate entry. Shared lower layers (ext2, block, 174 functions)
  need the parameter or a two-case variant of it.
- (c) Static at the syscall layer (pipe, TCP, syslog, the ext2 mutation
  take: the 87 functions that already have a witness), dynamic below it.
  Middle cost; two acquire entries to keep apart.

**D4. Scratch slots held across a sleep.** The maintainer's rule of
2026-10-17, enforced by `scripts/check_slot_pool_entries.py`, is "no slot is
held across a sleeping wait". Block I/O takes the device lock while holding
`BlockSlot`, `Ext2Slot` and often `SyscallSlot`.
- (a) Relax the rule to "no slot is held across an *event* wait": a slot
  holder may sleep for a TaskMutex ranked below the slots, and the slot
  acquire itself becomes a sleeping wait so that tasks beyond
  `KERNEL_MAX_CORES` do not spin for slots whose holders are asleep.
  `SlotPool.tla` gains sleeping holders. Recommended.
- (b) Keep the rule; the block device lock stays a spin for slot holders.
  This contradicts the #1586 acceptance for that family.
- (c) Move the scratch into per-task storage so there is no pool. Per-task
  memory cost not measured; a larger change than this issue.

**D5. The park under a held lock.** The full switch may reserve a successor
and enter an ASID rollover world stop, so it declares
`requires_irq_unmasked`, which the checker refuses under any
`lock_guard_<rank>` guard, masking or not (the probe's 87 sites). The ext2
"limited" park avoids this by always departing to idle; it declares only
`may_block`.
- (a) Every TaskMutex sleep departs to idle (one shape, no compiler change);
  the idle loop picks the next Ready process. Cost: one extra stack hop per
  sleep, to be measured on RPi5. Recommended as the starting point.
- (b) Refine the #809 rule so a non-masking guard (rank below 40) does not
  count, and allow the direct switch under such guards. Needs an argument
  that a world stop begun by a task holding a filesystem lock cannot wait on
  a peer that wants that lock.
- (c) Direct switch where nothing is held, to idle otherwise (today's
  split), at the price of two park shapes on one acquire.

**D6. Signals while asleep on a TaskMutex.**
- (a) Uninterruptible, as `mutex_lock`: signals stay pending; the existing
  killable wait of #1481 D1 stays on the exit teardown path only. procfs
  reports state `D`. Recommended.
- (b) Killable everywhere (`mutex_lock_killable`): every acquire gains a
  failure result all callers must handle.

**D7. Order against the #638 R6 flip.**
- (a) Stages 1 to 3 before the flip: the flip then removes the last five
  preemption `static_assert`s instead of living with a tick-long spin at
  eight lock families. Recommended.
- (b) Flip first; the spin is live under preemption, and #1586 follows.

**D8. Event waits.** With A in place, a wait for pipe room or data could
also happen in place, which is what Linux does (`pipe_write` drops the
mutex, sleeps, retakes it, and a blocking write returns only when
everything is written; R2's pipe returns a short count after a partial
transfer instead of sleeping).
- (a) Separate issue after #1586. Recommended: it changes `PipeWait.tla`
  and the restart contract of `SyscallAction::Block`.
- (b) In scope here.
- (c) Never: keep restart for all event waits.

**D9. The reader drain in `ext2_mutation_take`.** It spins in the same
function as a row entry.
- (a) Convert it with the mutation take (it already has a parking form on
  the dispatch route). Recommended.
- (b) Leave it; the function leaves the row but still spins for readers.

**D10. The boot thread.** Pid 0 stands on the boot stack and cannot park.
- (a) Leave it: boot, idle and evidence probes spin, and are what the row
  lists at the end. Recommended (the acceptance says so).
- (b) Give pid 0 a stack run so boot can sleep, as Linux's `init_task` can.

## 7. Staged plan (after the decisions)

Stage 0, measurement, no behaviour change.
- Rerun the `requires_irq_unmasked` probe on RPi5.
- Measure the debug images' depth at each wait point plus the park chain.
- At every existing park, compare the passed frame's address with the
  canonical slot under the kernel's assertions, in the existing lanes, so
  the derivation in stage 1 rests on evidence from real runs.
- Move the deferred reap out of the ordinary landing (to the idle loop or
  the syscall return) if the debug depth needs it; the deepest path below the park (3.3 of its
  3.4 KiB) runs through that reap.

Stage 1, the primitive.
- `kernel_process_task_mutex_park` loses `frame` and `original`; the three
  existing dispatch routes call the new form, so the set of sleepers does
  not change. D2's rule lands with its SPEC text and a `docs/wont-compile/`
  entry for a real context change under a live witness.
- Restamp `StackOwnership` and `TaskMutexAdaptive` rows.

Stage 2, callers that hold no other lock.
- `kernel_log_snapshot_take`, `pipe_lock` (readv, writev, the poll wait,
  `pipe_end_close`), `tcp_connection_take`, `ext2_mutation_take` with its
  reader drain (D9). `tcp_connection_open_slot` becomes a trylock with an
  invariant stop: it never waits.
- Add the nested-hold variant and control to `TaskMutexAdaptive.tla` before
  stage 3 needs it.
- Each family's row in `allowed_callers.tsv` shrinks to its no-task callers
  in the same commit; a planted task caller must be refused.

Stage 3, the nested lock.
- `block_device_take_unaccounted` and `virtio_net_tx_ring`, with D4's slot
  rule, `SlotPool.tla`, and D5's park shape. The held-across-sleep build
  check (section 4, A) lands here with its reviewed list.
- RPi5 measurement of the to-idle hop and of contended acquires.

Stage 4, close.
- `task-mutex-frameless-callers` lists boot, idle and evidence entries only
  (`init_once_begin`, the probes, the boot fixtures' own takes), and the
  per-family rows are deleted or name probes only.
- Remove the `KERNEL_PREEMPTIBLE` assertions these waits justified; update
  `kernel/CONCURRENCY.md` and `TRUSTED_BASE.md`; space review.

Follow-ups, each its own issue: delete the dispatch-level parked routes
(`syscall_pipe_parked`, `syscall_connected_parked`) that the general acquire
makes redundant; D8's in-place event waits; a FIFO or handoff wake in place
of the broadcast under the owner tag.

## 8. What was measured and what was not

Measured (2026-12-10, `cf9567949`): static depth to each wait point and of
the park chain on the production QEMU and RPi5 objects; guards live on every
chain to each wrapper; the number of functions between task entries and the
wrappers and how many carry a witness; the QEMU compile of the
`requires_irq_unmasked` probe.

Not measured: the debug images; the RPi5 probe; run-time stack watermarks;
the cost of the to-idle departure; any behaviour under QEMU or on the board.
No prototype of the frame-free park was built.
