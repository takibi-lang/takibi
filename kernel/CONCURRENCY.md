# Kernel concurrency

Authoritative for how this kernel synchronizes today, what each mechanism is
for, and which questions to ask before adding another one. Historical
narrative for any single decision belongs in `HISTORY.md`; this file states
current behavior and must be correct without reading it.

## Where the kernel stands

`kernel/lib/execution_model.tkb` holds two numbers, and most unsynchronized
state in this kernel is safe *because of* them:

- `KERNEL_ACTIVE_CORES` -- maximum cores the scheduler admits; it is 4. The
  runtime online prefix is 2 in maintained QEMU lanes and 4 on RPi5. Every
  online core takes timer interrupts and enters the syscall and scheduler
  paths. A process with no affinity mask is eligible on every online core;
  syscalls are dispatched on their affinity-admitted CPU, with descriptor
  validation, errno results and subsystem synchronization in the handlers
  (#1330). syslog reads the retained log on
  any CPU with no lock: a writer commits each record with a release
  compare-swap of its slot's state word, and a reader re-checks that word
  after copying and drops and counts a record reused while it copied
  (`kernel/models/LogRing.tla`, GitHub issue #613). The busy-pair fixture pins its workers during the
  staged boot checks, then widens them for the measured phase and alternates
  explicit CPU 0/1 affinity requests to observe actual migrations. The
  filesystem boundary is now a LOCK rather than an
  admission claim -- ext2 mutation excludes itself through
  `kernel/fs/ext2/mutation_lock.tkb`, and a reader that finds a mutation
  in flight waits for an interrupt and reruns on its admitted CPU
  (GitHub issue #775). mkdirat, unlinkat and renameat run on any
  core since #597, and so do symlinkat and linkat (#2628): each takes the guard before its path lookup, and a
  mutation waits for every CPU's counted readers, including a child
  execve's until its exec prepare has read the image.
  With an ordinary syscall frame, `mkdirat`, `unlinkat`, `renameat`,
  `symlinkat`, `linkat`,
  `truncate`, `ftruncate` and `openat` with `O_CREAT` or `O_TRUNC`
  park on a busy mutation lock or active readers, then recheck on the
  same continuation. They acquire syscall scratch after the readers drain.
  A `write` to an ext2 file runs on any core since #602: it reads the file
  position, checks its bound, writes, and advances the position all under
  the guard, so two writers sharing one open file serialize. A reader's
  position update is not under the guard: a `read` and a `write` through
  one shared open file on two CPUs can still race the position word, as
  two readers could before.
- `KERNEL_PREEMPTIBLE` -- 0. A timer interrupt taken at EL1 sets a flag and the
  switch happens at syscall return. That is `CONFIG_PREEMPT_NONE`, and it is
  why many field accesses need no lock. The exception is one window
  (`kernel/kernel/el1_preempt_scenario.tkb`): /bin/protocol-trace spins in a
  syscall, and a tick with the interrupted PC in that spin and the preempt count
  at zero switches. With the window shut no EL1 frame is produced, the quiesce
  state #1048 relies on, which the flip must keep reachable.

Process stack aliases share kernel-only L2/L3 tables across all roots.
The stack arena lock (`kernel/kernel/stack_arena.tkb`), a rank-30
`SpinLock` that masks nothing, serializes their edits. A cache miss publishes
the initialized leaf descriptors and, if needed, the parent link before a
stack becomes reachable through a process record. Eviction clears the
leaf descriptors and detaches an empty L3 table, completes a broadcast
inner-shareable invalidation, and only then returns either the table or
the stack run. A cache hit edits neither table.

A stack is not evicted where it is given up (#2738). The removal of a record
runs under the run lock, which masks, and a flush that other CPUs serve in an
interrupt cannot be sent or awaited there. The removal parks the run as the
spare and lists the one that parking displaces, as a linear `RetiredStack`
in a record made from the slot just freed, so listing never fails. A drain
(`kernel_process_retired_stacks_drain`), with interrupts open, takes one off
the list under the arena lock, unmaps it, flushes, and gives the pages back.
The drain points are the idle loop, the return to EL0 from an interrupt and
the allocation of a new stack. A drain that returns has given back every
stack listed before it was called. `kernel/models/StackRetire.tla` is the
model; that a listed stack is taken at all is its fairness and not a type. Reaping first takes the
generation's exclusive Reapable state under the run lock after the
hardware stack-owner record has reached Unowned. The physical handoff,
on the incoming or IRQ stack, publishes that change. A stale local SP
check is not the cross-core retirement protocol.

### Target model: full kernel preemption (#638)

The kernel targets full preemption: a timer interrupt taken at EL1 may
switch the running process, not only one taken from EL0. Explicit
preemption points are not an intermediate state. Until the flip, the
constant stays 0 and the code is prepared in types first.

The authority that disables preemption is a region,
`preempt_off (cpu) { ... }`. It mints the current CPU's authority
(`CpuHere`), which is the only index a per-CPU store accepts. The compiler
rejects a region from which `may_block` is reachable, with the same
reachability rule that keeps blocking out of interrupt handlers, and keeps
the `CpuHere` inside the region: no function outside the mint file returns
one, and none returns one from a region. The region is the lexical form of
the linear `PreemptOff` token that lifecycle spans hold, described below
(#1323). The region raises the current kernel stack's preempt count on
entry and lowers it at every compiler-generated exit. The count can be
read using the stack pointer without a `CpuHere`. The blocking leaves
check that the count is zero when preemption assertions are enabled. General EL1
preemption remains disabled with `KERNEL_PREEMPTIBLE` at 0. The opt-in
test window admits either the selected process at the test spin's PC
or, in its real-syscall mode, the selected process inside its syscalls.
For either mode, the IRQ-return consult reads the interrupted stack's
count and refuses to switch if it is nonzero or the priority-mask shadow
records that interrupts were masked.

An ordinary task start passes the caller's `CpuHere` into
`scheduled_process_start_on`. A child exit obtains that authority from
its existing lifecycle span. The derived CPU index and authority expire
when the span is consumed. The resume path receives the outgoing span
without the task-start CPU projection.
The linked start function changes from 58 to 52 instructions on QEMU
and from 54 to 46 on RPi5. The two local MPIDR_EL1 reads disappear
from each function. Counts describe the function body before and after
the change, since callers now supply the CPU authority.
The boot stack-arrival fixture and the ordinary current-task accessor
use the same CPU-indexed read of the live bit and generation handle.
The fixture reads under the run lock with the CpuHere it already holds.
The direct-current inventory rejects an additional reader outside the
shared accessor. Against 8ddde1b85, the combined task-start and
synthetic-root changes add 100 text bytes on QEMU and 84 bytes on RPi5.
Linked data, BSS, and usable RAM boundaries are unchanged.

What still depends on the constant is a worklist of three kinds: per-CPU
scratch (the kernel log, the memory block cache, process-image and syscall
scratch, crash capture), lock holders that must not be preempted (the page
allocator, TaskMutex, the terminal, the ext2 mutation lock), and others
(fixtures, terminal echo, process lifecycle). Scratch held across a call
that may block cannot be per-CPU: the region rule rejects it, and a sleep
would hand the CPU's buffers to another operation. ext2 was the first such
case and no longer depends on the constant: its scratch is a pool of
`KERNEL_MAX_CORES` slots, each reached through a linear `Ext2Slot` that an
entry point acquires (compare-exchange over one word per slot) and releases
(#638). Readers still take no lock, so #533's reader concurrency stands.
The block layer followed: a read holds its read-ahead run across the device
lock and the USB completion wait, so the run, the block cache's entries and
write counts, and the block counters are a pool reached through a linear
`BlockSlot`, acquired by `block_read`, `block_write` and the two other entry
points. ext2 calls the block layer while it holds an `Ext2Slot`, never the
reverse, so the two pools cannot wait on each other. The two-read boot mount
uses `ext2_mount_driver` and `block_read_driver` with the same pool order and
a borrowed `TestDriverPhase`. Cache and read-ahead hits take no device lock.
Each device command tries once, returns Busy on contention, and releases
before run publication or ext2 parsing. A failed read-ahead command can
still fall back to a separate single-block command. The ordinary block
entries retain their existing acquisition path. The rest of the first
kind moves the same way, or into regions where it
does not span a blocking call, before the flip.

The pools keep `KERNEL_MAX_CORES` slots under preemption (GitHub issue #993).
Holders can then outnumber cores, and an acquire that finds every slot held
retries with interrupts unmasked: it waits for the tick to switch to a holder,
not for a sleep, and `RECORDED slot pool wait:` counts it. There is no deadline,
because a wait ends when the holder does. That rests on one order: the ext2
mutation lock, then `SyscallSlot` or `ExecWindowSlot`, then `ProcessImageSlot`,
`Ext2Slot`, `BlockSlot`, then the lower TaskMutexes. So a slot holder never
waits for the mutation lock or for ext2's reader count, and an ext2 write takes
the lock before its slot, with one chunk's user copy under the lock.
`kernel/models/SlotPool.tla` checks this, including the two orders that
deadlock; `scripts/check_slot_pool_entries.py` holds the source to it.

Lifecycle spans that end at an exception return, in another function, hold the
same count through a linear `PreemptOff` (#1323): the reserved successor, the
switch, block and exit tails, the clone window, and a syscall's return. A path
that ends neither the span nor hands it to a resume does not compile, and
neither does a call made while the token is live whose callee may reach
`may_block` (#1350): a span keeps the task on its CPU, so a wait there can be
for a holder preempted on the same core. A failed clone's descriptor releases,
which can close a pipe end under its TaskMutex, therefore run after the clone
window's span ends (`unified_fd_clone_undo_finish`). The
`after_switch` hook, and each idle entry, resets the count on the far side of
the stack change, as Linux's `schedule_tail` does. Exit and clone cross the
syscall action table's assembly on the way, where the count stands in for the
token. The [compiled caller policy](../scripts/allowed_callers.tsv) confines
`preempt_span_resume` and `preempt_span_adopt` to reviewed callers. The
clone-child return is the sole adopter, and its mint checks that the current
stack's count is one. The syscall assembly still supplies the corresponding
stack and count. The [linked handoff check](../scripts/buildcheck_kernel_asm_invariants.py)
checks that the EL0 IRQ, EL0 restore and EL1 IRQ entries select the returned
stack pointer before calling their hooks with IRQs masked. The EL1 hook
resets the count through the shared landing code only when a switch was
committed. The [StackOwnership model](models/README.md) checks stack
ownership and selected resets within its bounded state space.

Execve's commit holds no span: it stands on its own stack as its own
current process throughout, and a switch inside it would save an El1 frame
below the El0 frame being rewritten, which nothing reads until it resumes.

A fourth dependency names no constant: a raw `cpu_id()` read outside a
region assumes the task cannot move to another CPU before it uses the
index. `scripts/check_raw_cpu_id_sites.py` counts those calls per file, so
the worklist cannot grow unseen; the flip reviews each file and either moves
its sites into a region or records why a switch cannot happen there
(interrupt context, IRQs masked, boot) or does no harm (a diagnostic).

A fifth names no constant either: a `struct per_cpu` field written in one
region and read in another. The type keeps the authority inside each region,
but the task may stand on another CPU by the second one, and the globals ratchet
counts the store as protected. `scripts/per_cpu_carried_fields.tsv` lists every
field with what such a task finds there, and `scripts/check_per_cpu_carried_fields.py`
refuses a new reader, writer or region until its row is reviewed again. Task
state does not belong in one: a value of one task's operation is a local or a
slot, as `syscall_ext2_reader` became (#1323).

Raising either prints a worklist: files assert the constant they depend on
with a per-site message. The compiler's `--require-execution-model
kernel/EXECUTION_MODEL` (GitHub issue #988) requires every file with a mutable
global to carry a `static_assert` whose condition names a constant (a mention
in a comment does not count, GitHub issue #814) or appear in that file's exempt
list with a non-empty reason, because two files that depended on the core count
without saying so were each found by accident.

An assertion message is prose and nothing checks it stays true. Three went
stale within days of their subject being fixed. Re-read the assertion when you
change what it is about.

## Exec argument handoff

A child's exec allocates its argv page before returning `ChildExec`.
The result moves its linear `PageOwner` and the dispatcher passes it to
the exec tail on the Takibi side, using the syscall's entry frame (#1080).
The tail obtains the running-process authority for prepare and passes the
page by ownership. Prepare uses it to stage the arguments and frees it
before returning its result. The page belongs to the task through this
handoff and needs no CPU pin or non-preemption assertion for its lifetime.

The syscall's ext2 reader registration stays with the dispatch continuation
and is released after prepare. Handler scratch uses borrowed `SyscallSlot`
pool slots held around their bounded sections (#638).

## Clone publication

A new clone stays `Constructing` while its VM, descriptors and copied frame
are installed. Neither a Ready claim nor the successor walk may select it.
The install transition consumes that state into Running under the run lock;
the parent's saved frame is stored before the same section makes it Ready.
Cancellation consumes Constructing directly into Exited. These are logical
publication boundaries, not proof that the old CPU has left a process stack.
Rollback validates the still-Running parent and its child-list head under the
run lock, restores that head to the cancelled child's next sibling, and only
then reaps the cancelled record. Older live children and zombies remain linked.

## Core 0's idle context

Core 0 idles on its boot stack, as every peer idles on the PSCI boot stack
it started on (GitHub issues #592, #821, #831): `main()` never returns, and
once it has handed off nothing else stands on that stack, so it is entry 0
of the idle stack array every core indexes, and the loop is the peers' one.
It goes there first when `main()` ends, and after that only
from a syscall return that found no other process core 0 may run while the
returning process's affinity excludes core 0, and only when core 0 stands
on that process's own kernel stack -- a clone child's first return still
stands on its parent's. The hand-off is the peers' ordering: publish no
current process, move SP off the process stack, then make the process
Ready with its stack unowned under the run lock. The idle loop takes the
process that has been Ready longest of those the core may run
(`kernel_process_next_ready`, the pick of every switch; GitHub issue
#2513), PID 1 included -- on every core since #775, as skipping it left
init Ready and never run whenever its child exited on a peer. Since #831 core 0 also reaches the loop when `main()` ends: it gives
the boot thread back, leaves the boot stack (`kernel_idle_boot_enter`), and
starts PID 1 from the loop like any Ready process. An exit with no
successor idles the same way (the exited process's stack is released by
`kernel_process_stack_idle_complete`), and so does a wait: a block with no
Ready successor publishes Blocked under the run lock, after the same last
looks a switching block takes (`kernel_process_block_would_miss`), and the
CPU idles; the stack is released by `kernel_process_stack_idle_blocked`,
and until then `scheduled_process_ready_take` will not start the process
even if a wake has made it Ready (GitHub issue #583). wait4's ChildExit
blocks this way too since #550.

A child's exit that wakes its parent may start the parent at once, on the
exiting CPU, without passing through `scheduled_process_ready_take`. Since
wait4 runs on a peer (GitHub issue #609) that parent may have blocked on
another CPU that still stands on its stack, so the direct start checks the
stack's owner itself and otherwise leaves the parent Ready with its wait4
rewound. `scheduled_process_start`, which every start passes, fail-stops
with activity `start-on-owned-stack` if any path starts a process on a
stack another CPU owns (`StartsOnFreeStack` in
`kernel/models/StackOwnership.tla`). A zombie is likewise not collectable
while the CPU that ran its exit still stands on its stack: the zombie
searches skip it, and wait4 waits for an interrupt and asks again;
`scheduled_process_exited_take`, which every reap passes, fail-stops with
activity `reap-on-owned-stack` if a path does not. The take is also
exclusive (GitHub issue #1294): it moves the record from Exited to Reaping
under the run lock, so of two reapers that found one zombie under earlier holds
-- a deferred reap of an ignored child and its parent in wait4 or its exit
drain -- the second gets Missing and does nothing
(`kernel/models/RecordLifetime.tla`).

`kernel_process_block_would_miss` is where every wait reason answers the
decide-then-sleep question (GitHub issue #550): a wait decides in one
critical section and publishes Blocked in a later one, so an event can
arrive between them and find no Blocked waiter. Each reason either
re-checks its event there, under the lock its waker takes -- UartRx,
UartTx, ChildExit (the awaited child, by the pid wait4 recorded), Signal,
Pipe (whether the pipe's wake already took the name, "Pipes on any CPU"
below) -- or names what delivers the event again: core 0's tick wakes every NetRx
waiter and every waiter whose deadline has passed. The function is one
`match` with no default arm, so a wait reason added later does not compile
until its answer is written there. `kernel/models/Wait4Block.tla` checks
the ChildExit re-check, and `kernel/models/PipeWait.tla` the Pipe one.

A timer tick taken from EL0 idles a CPU too, on any core, when the
interrupted process's mask no longer names that CPU and nothing else Ready
may run there (GitHub issue #582). The ordering is the same, but the entry
has already done its first two steps: the lower-EL IRQ entry runs its
handler on the IRQ stack and has released the process's stack
(`kernel_process_stack_interrupt_depart`). The handler therefore publishes
no current process and makes the process Ready under the run lock. It
acknowledges the interrupt, and only then leaves the IRQ stack for the
idle loop (`kernel_timer_tick_leave`).

## An idle core and a process that becomes Ready

A core in the idle loop looks for a process it may run, masks its interrupts,
looks once more and waits. The second look also marks the core as one that waits,
in the same hold of the run lock (`kernel_process_idle_wait_begin`). Whoever makes
a process Ready sends one core that waits and may run it an SGI, whose handler does
nothing: that the wait ends is all (GitHub issue #2321). Before it, the core saw the
process after its next tick, 7.8 ms later on average.

The core that makes the process Ready keeps it when it may run it itself and has no
other Ready process. Whoever writes to a pipe, unlocks or forks mostly waits next, and
its core then takes the process. Sending each of these to another core made a hand-over
between two CPython threads take twice as long on QEMU. A process kept by a core that
computes on instead waits for the next tick, its own or an idle core's, as before.
`kernel/models/IdleKick.tla` is the model.

## Core roles

Every core's role should be as equal as possible, and wherever one core
stays special the reason is written down (GitHub issue #775). This is the
inventory, checked against the code on 2026-10-18. In `.tkb` code a
comparison of a core identity with a literal core number is a compile
error unless an `#[expect(fixed_core, reason = "...")]` says why (lint
`fixed_core`, SPEC.md); fixture files whose scripted roles name cores on
purpose say so once with a file-level `#![expect(fixed_core, ...)]`. A fixed core reached any other way -- a
constant such as `SECONDARY_CORE_ID`, an assembly branch, an interrupt
route -- is listed here by hand.

Symmetric now:

- Taking a timer tick, entering the syscall and scheduler paths, and running
  any process whose affinity allows the core. Every core's tick takes the one
  entry `kernel_tick` -> `timer_irq_handler` (#932): rearm, the per-core
  tick count, the tick-wake, the profiler sync and the busy-worker note are
  each this core's own. No tick tells another core anything (#1675): the
  core-0 tick SEV is gone, a waiter in `interrupt_wait()` wakes on its own
  core's tick, and `usb_xhci.tkb`'s `usb_await_event` bounds its wait by
  elapsed counter time (`timeout_ms` tick periods) rather than by counting
  wakes. A riscv32 hart arms its own Sstc `stimecmp` and takes the same
  `timer_irq_handler` and `kernel_tick` (`kernel/kernel/tick.tkb`), but on the
  interrupted process's kernel stack, since it has no IRQ stack.
- Deadline and NetRx wakes (#829): a process blocked on a deadline or a
  NetRx retry is queued on a tick-wake queue of the core it blocked on,
  and that core's own tick wakes it (`kernel_process_tick_wake_if_due`
  from `timer_irq_handler`). Since #2154 a core has 64 queues by the tick
  a deadline falls in (`kernel/lib/tick_wheel.tkb`) and one for the waits
  every tick ends, so a tick looks at a sleeper once in 64 ticks and not at
  a wait that no tick ends at all. A long core-0 mask no longer delays
  a peer's sleeper (`/bin/peer-sleep`, the peer_sleep_mask view, which
  since #863 reads what the waking tick recorded through
  `kernel_process_tick_wake_watch` rather than sampling the sleeper;
  `kernelcheck-race-window-830-qemu` boots a tick-wake one tick late
  (window `905-late-wake`) and requires the view to refuse it). An
  affinity change leaves a queued sleeper where it is: the wake only
  publishes Ready, and any allowed core runs it.
- Starting a world stop (GitHub issue #632) and serving one.
- The PMU overflow line: every core enables its own through
  `gic_pmu_core_enable` and samples in one dispatch branch (#775; core 0
  had its own enable and its own branch before).
- The NIC interrupt (#830): virtio-net on QEMU and GEM on RPi5. After each
  handled interrupt, the handling core retargets the SPI to the next online
  core: one GICD_ITARGETSR byte write and a rotation counter
  (`kernel/kernel/nic_irq_affinity.tkb`), called by both platforms'
  dispatch before the fixed-core test. This is a maintainer decision
  (2026-10-19), and these are the reasons for it. Both handlers are
  trivial: they acknowledge the device and send SEV. The TCP work runs in
  syscall context on the consumer's core under the network capability
  (#826, #828), so which core takes the interrupt does not decide cache
  locality. Linux routes each SPI to one CPU and lets irqbalance move it
  now and then; rotating on every interrupt is the cheap form of that
  here. Following the waiter (steering to the core blocked on NetRx) is
  deferred as YAGNI until there is a multi-queue NIC or protocol work in
  the interrupt. The only driver state the handler shares is virtio's two
  IRQ flags, which are release/acquire AtomicWords. The #829 tick-wake
  lists and the capability store needed no change. The boot fixture pins
  the SPI to core 1 for ARP and ICMP, then lets it rotate for the TCP
  echo; the `nic_irq` view asserts both phases. Its negative control,
  `kernelcheck-race-window-830-qemu`, pins the SPI to core 0 instead and
  must fail.
- The xHCI interrupt on RPi5 (#830, xHCI slice). It rotates like the NIC,
  through the same `irq_rotation_core`
  (`kernel/platform/rpi5/xhci_irq_affinity.tkb`). The handler clears
  IMAN.IP and USBSTS.EINT, both write-1-to-clear, and sends SEV. It no
  longer rewrites ERDP to clear EHB: that read-modify-write would race the
  consumer's ERDP advance on another core, so the event consumer is now
  ERDP's only writer (maintainer decision 2026-10-20, option A). It clears
  EHB after each event it takes and, rewriting its own dequeue pointer,
  whenever a poll finds the ring empty, so a stale EHB cannot silence the
  next event (without that, the RPi5 boot hung at the first child exec). The
  boot report after USB provisioning asserts that at least two cores took
  xHCI interrupts (`usb_storage` view). There is no separate RPi5 negative
  control; the NIC's QEMU control covers the shared rotation (decision
  2026-10-20, option B).
- Crash capture on a fault, and the per-core rows of DDB's `intr` and tick
  views.
- The idle path: every core leaves a process's stack through the same four
  `kernel_idle_*_enter` entries for the same `kernel_idle_loop` (#821). Its
  idle stack is entry `cpu index` of one array starting at the boot stack:
  every core idles on the stack it booted on (#831; core 0 had a separate
  idle stack while its boot stack held `main()`'s frames and slot 0's
  context). Every peer runs the peer log probe (the boot probes bullet
  below).
- The UART interrupt and DDB entry by BREAK (#830, UART slice). The SPI's
  ITARGETSR names every online core (GICv2 1-of-N, maintainer decision
  2026-10-23), rewritten after each handled interrupt as cores come online
  (`kernel/kernel/uart_irq_affinity.tkb`); both dispatches take it before
  the fixed-core test. Because this handler moves data, one core at a time
  serves it: a core that finds it busy leaves at once, and the level-held
  source raises the interrupt again for whatever the busy core left.
  A BREAK enters DDB on the core that saw it, after its EOI, and the world
  stop takes the others. The TXIM disable for XOFF now holds the console
  lock like every TXIM enable. The boot report asserts that at least two
  cores took UART interrupts (`uart_rx_irq` view); the DDB lanes read the
  entering core from the `ddb: break` line.
- Console ownership for terminal paths (#830, maintainer decision
  2026-10-23, option C, after Linux's nbcon): one atomic word
  (`kernel_console_owner`, `kernel/printk/log.tkb`) holds an owner priority
  and cpu and a TERMINAL bit. A stack-guard emergency (1), DDB (2) or the
  crash console (3) takes it by compare-swap over a strictly lower
  priority from any core, and the transmit queue is live only while the
  word is zero. The non-returning two set TERMINAL even when outranked;
  DDB's continue gives back what it displaced only while its own owner field
  is still there. `kernel/models/ConsoleOwner.tla` checks it. Before, core 0
  alone could stand the queue down and a peer got `NotConsoleOwner`.
  Every ordinary checked FIFO store holds the console guard across its
  room observation and DR write. A complete stop may interrupt that interval.
  After its final UART byte and before releasing peers, the returning DDB
  waits for one free slot under the existing stop borrow, without taking
  the stopped console lock. The hardware can only free more slots before
  the one held checked writer resumes. This retains the debugger's existing
  polled-device progress assumption and adds no wait to input requests.
- UART input-flow requests: the RX handler, a terminal read that drained
  the receive ring, and a termios change publish/coalesce the latest STOP
  or START under the console lock (`kernel_log_terminal_flow_request`).
  The request does not wait for FIFO or queue room; the existing masking
  lock can contend, so this is not a wait-free claim. TX IRQ service and
  existing bounded drains deliver it behind the normal bytes already
  queued at publication. A signal flush adjusts that queue-position fence.
  A peer's XOFF pauses ordinary terminal bytes, not our independent flow
  response. There is no periodic idle/syscall-entry poll or separate worker.
- The boot contention probes (#756): core 0 arms each from the boot
  sequence and every other online core joins it from the idle loop, each
  per-core word indexed by its own id (`kernel/lib/peer_round.tkb`: a
  per-round barrier, PeerRound, and per-core counts, PeerTally). Two
  cores is the degenerate case. Since #848 the boot probes that were
  written for core 0 and CPU 1 take every online core too:
  `world_stop_probe` stops every online core and checks each peer's ticks
  while the stop is held and after it is released; every peer writes the
  peer log probe's lines and, on its turn, the peer console probe's
  records. Both run in core order (each peer's log lines after the core
  below it has committed its own; the console turns given by core 0), so
  the `dmesg` and `peer_console` views can enumerate them.
  The freelist fixture keeps the primary admission bit and registered peer
  bits in one atomic word. The primary closes admission and waits on each
  registered peer's own tick window. A phase consumes a private linear
  quiescence witness to reset the fixture. A failed drain yields no witness
  and fails the boot fixture. Core 0 also opens and closes admission for
  the signal fixture; peer registrations occupy the same gate word. A
  failed signal drain leaves its standalone record in place and lets the
  boot driver continue after reporting failure.
- The console cost counters (`console: tx spin` in the boot report, #454):
  every core's spun and sent bytes are counted, in atomic words (#775).
  They counted core 0's alone, as "the TX interrupt owner", which stopped
  being true when the UART interrupt and console ownership moved to any
  core (#830).
- An ext2 read that finds a mutation in flight: the calling core, whichever
  it is, waits for an interrupt and reruns the syscall in place
  (`kernel_syscall_dispatch_action`, #775). A peer used to migrate the call
  to core 0 to wait there.
- PID 1 (#831, maintainer decision 2026-10-20): an ordinary pooled
  process. The boot driver creates it Constructing, maps BusyBox init into
  a root of its own, and publishes it Ready with a first frame on its own
  kernel stack (`kernel_process_init_publish`). `main()` then gives the boot
  thread back and ends in core 0's idle loop, which starts PID 1 through
  the same `el0_context_resume` as every resume; that first start opens
  dispatch on every core. From then on PID 1 runs on any core its mask
  allows (`kernel_process_cpu_allows_slot`, #775), its exec is an ordinary
  exec, and its exit stops the kernel (`kernel_syscall_init_exit`), as
  Linux's does. No placement, stack-run or address-space branch names a
  slot any more; root 0 is the kernel's own root. With a pooled kernel stack
  of its own, PID 1 is no longer in kernel preemption's way (#638).
- The boot fixtures stand on a pooled boot thread, pid 0, as Linux's boot
  code stands on swapper (`scheduled_process_alloc_boot_thread`, #831): no
  EL0 frame, no stack run (it stands on the boot stack), and root 0 for its
  address space. Its own mask names the CPU that runs boot, so no idle loop
  takes it (the boot row).

Special, with the reason it stays so today:

| Role | Where | Why core 0 | Could be symmetric? |
|---|---|---|---|
| Boot | `boot/entry.S` parks every MPIDR but 0; core 0 runs `main()`, the GIC distributor, device bring-up and the boot fixtures (on the boot thread, pinned there by its mask), and its idle loop takes the first process after `main()` hands off (`kernel_process_secondary_start`) | the firmware hands off one core, and machine-wide state is initialized once; PID 1's first entry is then deterministic, which the oops lane's fault injection relies on | no: one core has to come first |
| Test-driver phase | `kernel_test_driver_phase_premise` (`kernel/kernel/process.tkb`), the begin of the TestDriverPhase the ext2 and gem_tx fixtures borrow (#1462) | the fixtures run on the boot thread, which only core 0 runs before the boot handoff; the begin stops on any other core | no: it names the boot core's phase |
| PSCI start authority | `cpu_start_reserve` (`lib/occupancy.tkb`) | starting cores is a boot phase; no hotplug exists | only with CPU hotplug, which nothing needs |
| dmesg's cpu column | `kernel_log_snapshot_line` prints `cpuN ` for every core but 0 (#465) | only so that core 0's lines keep the format every view and the single-core boot already read; the old reason, "the console owner", stopped holding with #830 | yes, by printing the column on every line; that changes the dmesg format every view parses, a maintainer choice recorded on #775 |
| Fan check | `rpi5_fan_tick` (`kernel/platform/rpi5/fan.tkb`): one tick in 64 of core 0 reads the temperature and may switch the fan (#2322) | one check a second is enough, and core 0 is online first | yes, by letting any core's tick claim the second with a compare-swap on every tick; nothing needs that |
| Two-core probes and fixtures | the spread-timer and busy-pair fixtures | each is an experiment written for core 0 against CPU 1 | no: the fixed pair is the experiment |
| Contention probe primary | every `*_contention_probe` and its siblings in `kernel/init/contention_probes.tkb` | the boot sequence runs on core 0, so it arms the probe and counts as participant 0; the peers are symmetric among themselves (#756) | only if probes ran outside the boot sequence |

## State transitions and the run guard

The spread fixture observes the timer's no-successor leave through a
test-only rendezvous. Its parent stays on CPU 1 and arms its Ready child
under the run guard, publishing the child's CPU 0 mask in the same section.
The next lower-EL timer for that exact child's generation on CPU 0 changes
the mask to CPU 1. Only the successful tick leave, after publishing Ready,
records completion. Parent polling checks both generation-bearing handles
under the same guard; it permits wait4 only after that observation. Fixed
sleep durations and ordinary syscall migration cannot establish success.
The child's arithmetic is finite, and polling has a failure watchdog.
Premature polls, non-child requests, wrong-CPU requests and repeated arming
are refused. The observation is idempotent, and a completed rendezvous can
be reused only after its previous child's handle becomes stale.

This is runtime evidence, not a static proof of timer progress. The trusted
points are the timer's entry/leave hooks and the private run-guard-protected
rendezvous state. Both platforms exercise the shared implementation. The
QEMU negative control removes the actual tick leave and requires the
fixture's missing-ToIdle diagnosis even if a later syscall migrates the child.

Every take that mints a process's linear state -- Ready, Running,
Blocked, Exited -- borrows the process-run guard (GitHub issue #589), so a
transition out of any of them without the lock is a compile error. The
Blocked take was the gap #587's three unlocked interrupt-side wakes went
through. Code that must run the real transition without the lock does so
only by forging a guard with `process_run_guard_forge_unlocked`, which is
`unsafe` and counted in the trusted base: the two-core probes. The block
and wake transitions (`scheduled_process_block`, `scheduled_process_wake`)
take the guard too, because they queue and unlink the record on its core's
tick-wake queues (#829), and every step to Ready puts it on a Ready queue
(#2154): the step answers a linear `ProcessReadyOwed` that only
`process_ready_enqueue` takes. `kernel_process_reap_zombie` takes the lock for the child-list
unlink and the Exited take only; the teardown after it runs outside,
because a world stop reached from there needs peers able to acknowledge
it.

## ProcessRecord pointer lifetimes

Ordinary record pointers borrow the process-run guard, the scheduled owner, or
Running evidence. The owner and Running paths need no additional run lock or
pin. Such a pointer does not open the record's own fields: the address space
and the other backing words, the identity and the fields that only a creator
writes are opened by `ProcessCurrent` or `ProcessReserved` (below; GitHub
issues #2135, #2620). These authority indices have different meanings (generation, slot, lock
address); they are not proof of different physical records.

`scheduled_process_slot_remove` declares
`record_mutates_ProcessRunGuard`; `scheduled_process_reap_remove` declares
`record_mutates_ScheduledProcessOwner`. The compiler rejects a live record loan
at either boundary, including through helpers or another authority kind. End
the pointer's lexical scope before destruction. Scalar snapshots can survive.
This catches removal by the same lock holder as well as use after unlock.

The owner lookup validates the indexed allocation generation under the
existing pool lock and uses a private `loan_transfer` before releasing its
pool view. Its returned loan remains tied to the owner. The pool generation
is preserved into the creating owner's index rather than copied through an
unindexed mutable temporary. Run-lock and current-process accessors retain
that same locked pool proof in a private indexed wrapper, transfer its loan
to the existing guard or erased current view, then consume the wrapper.
There is no bare production lookup; only the diagnostic peek drops its proof.
The current lookup uses a generation-checked probe under the pool lock.
The private wrapper mint associates that probe with the borrowed lifetime
authority; that allocation/domain association remains reviewed trust.
The run lock excludes peer removal, ownership excludes removal without consuming
that owner, and the current Running or still-Constructing process cannot be reaped by a
peer under the existing scheduler protocol. This is not a proof of the
scheduler/allocator or a reason to remove field locks.

`ProcessCurrent[generation, phase]` is a private, linear erased view. Readers
borrow the entry witness instead of minting one in each helper. Clone consumes
the parent's Running witness and returns the child's Constructing witness;
rollback consumes that child witness and returns the restored parent's Running
witness. Installation preserves the child generation while changing its phase
to Running. Failure returns the original phase witness. Exit and suspension
consume the witness before changing logical current or making it reapable.
The checker-only `changes_witness_ProcessCurrent` contract rejects a context
change or departure from Running/Constructing with any remaining live current
witness, even without a retained record pointer. Boot-only calls with no live
process retain the existing current-live
gates and the boot thread. The view proves nothing by itself; that the record
exists is an audited premise (below), which `scheduled_process_record_current`
and `scheduled_process_record_owned` stop on rather than absorb (GitHub issue
#1289). Records leave the pool by a Reapable owner's removal, by an unpublished
record's own rollback, by a probe's own slot, and by the boot table reset, which
runs before dispatch opens. An owner outlives a run-lock hold only as the one
a start hands back (a reservation: the start wrote Running, and only the process
itself exits, which runs nowhere yet), as the exclusive Reapable take, or while
the record is being created and no handle exists. The compiler holds the other
takes to this (GitHub issue #2620): the Ready, Constructing, Running and Blocked
takes declare their result `@ lock`, so their owners and tokens cannot be used
after the run guard is released, and a second take in a later hold makes no
second owner.

`ProcessReserved[generation, state]` is a linear struct that only process.tkb
makes: the right to the own fields of a record that no CPU runs. Its one mint,
`process_reserved_new`, takes the state token that its state comes from, at
four places: a new record's two (`scheduled_process_alloc_finish`,
`scheduled_process_alloc_boot_thread`, Constructing), a start (Running), whose
write of Running stops the kernel unless the record is still Ready, and the
exited take (Reapable), which writes Reaping. An owner from any other take
gives no write, so two takes of one record make no second writer. The state
says what the reservation may be used for: only a Constructing one writes the
creator's fields and publishes, only a Running one installs the root or gives
a Running token back, and only a Reapable one is torn down. A reservation ends
where another CPU may have the process:
`scheduled_process_publish` consumes it, `scheduled_process_reserved_running`
consumes it and returns the Running token that a yield, a block or an exit
takes, `process_resuming_new` consumes it for the successor of an exit, and
the reap consumes it before the record is removed. One Ready process starts
once: the second start of one hold finds the record Running. The compiler does not keep that tie on an owner that a function
hands back, so `scripts/check_process_record_bare_uses.py` refuses such a
function that neither repeats the tie nor is one of the listed ones. Two takes
of one record within one hold both succeed; nothing counts them. That the
running take is given a process that this CPU runs is its callers' premise,
which no type states.
The source check inventories entry and transition mints and requires
that contract on every current-handle/current-live writer and state-writing
primitive that consumes Running or Constructing. The synthetic early-Ready
probe consumes and restores its own Constructing witness around the mutation.
The bulk release boundary carries the same contract, inherited by table reset
and initialization. Ordinary reap retains its Reapable-owner contract and may
collect another process while the current witness remains live.
Private mints,
complete annotation of physical context changes, and remote CPU protocol
correctness remain trusted. One function may claim the opposite,
`preserves_witness_ProcessCurrent` (#1586, maintainer D40):
`kernel_process_sleep_in_place`, the frame-free in-place sleep, reaches the
departure but fail-stops on landing unless the task that returns is the one
that left, so a caller's witness and its loans survive that one voluntary
suspension. The compiler allows one preserving function per kind.
Involuntary suspension (preemption, #1626) must still revise this boundary.

The destructive-loan contracts add no instruction or lock section. Owner
lookup keeps one existing pool acquire/release and adds the expected-generation
comparison; there is no extra run lock or pin. This does not reduce existing
run-lock contention. Unlocked retained
readers without these authorities would need a separate reclamation protocol.

## Signal words

`pending_signals` and `signal_mask` are read-modify-written by a sender on
whichever CPU it runs on and by the target on its own (GitHub issue #570).
They are in `ProcessRunPart` (`kernel/kernel/process_signal_state.tkb`),
which is private to that file and reached only with the guard of the
process-run lock (GitHub issue #2325). Delivery takes the guard its caller
holds -- the exit path's own, or `kill`'s, taken around the delivery only.
Nothing delivery calls takes that lock again.
`kernel/kernel/signal_contention_evidence.tkb` shows the lost update with a
forged guard and none under the lock. DDB copies the words with the machine
stopped.

What the threads of a process have together is in `ProcessSignals` of their
thread group (`kernel/kernel/thread_group.tkb`, GitHub issue #2372): the
signals sent to the process and its action table, under the same lock. A
fork copies the table, 992 bytes on a 64-bit target, in the hold that
publishes the child, so that no sender finds the child with another's
actions; every CPU that wants the lock waits that long. A
sender reads two masks of the table, caught and ignored, and every function
that writes the table writes the masks in one hold (GitHub issue #2402). So a
sender sees the old action or the new one: a signal is sent before
`rt_sigaction` or after it. The umask is in the group too. A thread's own
part is `ProcessRunPart`: its mask and its waits. A record names its group
from its creation until its removal, and the group goes with the last record
that names it; both are holds of the run lock.

The threads of a group are a list through their records, under the run lock
(#2373). One thread is the leader: it has the pid, the children, the timers
and, for its lifetime, the address space and the descriptors, which the
others name and do not own. Another thread's end gives back its stack and its
record alone. The leader gives the shared things back when it is the last one
with a record (`thread_group_wait_alone`), so no thread stands on them then;
`execve` waits in the same way before it replaces them.
`kernel/models/ThreadGroupExit.tla` is the model. A signal for the process
wakes one thread, the leader if it does not block the signal, else the first
that does not; the bit in `routed` says that a thread was told, and a thread
that blocks the signal or ends hands it on.

A futex waiter is a bit and a key in the thread's record
(`kernel/kernel/futex.tkb`, #2374), and there is no queue beside it: a wake
walks the threads of the group, or for a word in a shared page every record,
under the run lock. `kernel/models/Futex.tla` is the model.
A wait for a record lock (`F_SETLKW`, #2377) or a flock (#2652) is the same wait with a key for
the file: the thread queues, then tries the lock under the table's lock, then
sleeps, and whoever gives a lock of the file up wakes all of its waiters.

What a process executes (command line, exec inode, session) is in
`ProcessExecPart` under the run lock, and its identity (executable path,
ids, alternate signal stack) in `ProcessIdentityPart`, which only the
process itself reaches, or fork before the child is published
(`kernel/kernel/process_exec_state.tkb`).

The family links and the thread links are in `ProcessFamilyPart`
(`kernel/kernel/process_family_state.tkb`), and the CPU times and ITIMER_REAL
in `ProcessTimePart` (`kernel/kernel/process_time_state.tkb`), both under the
run lock. The parent state and whether the process has a child are atomic
cells: the process reads them of itself with no lock, on a tick and on a
syscall return, and they are written only with the guard. The parent state is
one word, Root, Linked or Orphaned, and a reap of the parent is one store, so
a reader without the lock gets one of the three and never a state between
them (`kernel/models/ParentLink.tla`).

What a waker names a waiter by (the pipe, the futex word, the ext2 key, the
poll mark, the signal set, wait4's pid and status pointer) and what a syscall
keeps for its rerun are in `ProcessWaitPart` under the run lock
(`kernel/kernel/process_wait_state.tkb`). The wait a syscall has decided on is
apart from it: the reason, the deadline and what the deadline answers are
atomic cells. The running process writes them with no lock on its way to a
block; a waker reads and writes them under the run lock, when the process is
Blocked or just made Ready. The lock orders the two: the process publishes
Blocked in a hold that comes after its stores.

A record's affinity mask, its places on the scheduler's queues, and the kernel
activity that the stack handoff parks, are in `ProcessSchedulePart` under the
run lock (`kernel/kernel/process_schedule_state.tkb`). A fork copies the
parent's mask in one hold, since `sched_setaffinity` on another CPU writes it.
Which core stands on the record's stack is in that part too: every start and
reap asks for it in the hold that decides, and the CPU that leaves the stack
clears it in a hold.

The two stack pointers of the context switch are one atomic cell each
(`ProcessSavedFrame` and `ProcessOrdinarySave`, same file). The departing CPU
stores the frame address in a hold of the run lock, and the departure in
assembly stores the other word with a store-release before the handoff gives the
stack up in a hold. A CPU starts the process only in a later hold, in which it
sees no stack owner, so it sees both words. Takibi writes them with the guard,
apart from a new record's first frame, which only its creator writes. They are
read with no lock: by the process itself, the reaper of its record and a trace.

The handle of a process's address-space backing is in its record twice
(`kernel/kernel/process_backing_state.tkb`). One copy is read under the run
lock, by whoever has a slot or a pid. The other is read by the process
itself, as on a page fault, and through an owner, without the lock. Both are
written in one hold by a function that also has the owner.

Fork takes effect in one hold of the run lock (GitHub issue #2401). Before
it, no lookup finds the child. In it, the child gets its pid, state,
session, command line, mask and actions, unless the parent has a signal it
must act on: then no child is created and the call starts again, as Linux's
ERESTARTNOINTR. A signal the parent blocks or ignores counts as sent before
the fork, so the child does not have it.


A syscall-return scheduler selection gives its EL0 successor a dedicated
one-word restore value. The Stay, EL1, ordinary continuation and IRQ paths
keep their own return entries. The selected generated restore masks IRQs,
adopts the frame's SP, and calls its hook with that SP. The hook claims the
physical stack and uses the same task generation for the EL0 frame and
the Running witness passed to signal delivery. The source checker treats
the selected restore as a wait boundary for all five scratch-slot pools.
The linked gate checks that the compiler-recorded declaration supplies
the actual hook and that the selected restore is its sole linked caller.

Before committing a syscall-return switch, the scheduler checks that a
selected EL0 frame is aligned and starts at the canonical top-of-stack
frame slot and that the selected task has no registered wait key. The
normal 16 KiB usable stack, 16-byte top reserve, and 816-byte saved frame
leave 15,552 bytes below that slot. The incoming task is the only
installer of a key for that task. Peer notifications can clear a matching
key, so the empty state survives until the task registers its own wait.
Refusal uses the same reservation cancellation as ordinary resume
refusal, before changing the outgoing saved frame or publishing the
incoming task. Generic scheduler callers retain their existing admission.

A terminating signal at this entry reserves an aligned 192-byte
caller-owned continuation slot in the selected hook before it consumes the
signal or detaches any FD. The hook binds that slot to the same task
generation as the frame and Running witness. If descriptor teardown finds
a TCP connection Busy, the task registers its exact connection key,
rechecks under the run lock, and parks through the reserved idle departure
with the existing tagged save; the owner's release wakes the same task,
which lands on the same slot and frame and retries the take. A refused
registration is distinct from a missing connection. The fatal signal is
held unconsumed across the registration (maintainer D1, #1481): a refusal
puts it back pending, leaves that FD and the later ones attached, and
returns the same task, identity checked, to its unchanged adopted frame.
The next return to EL0 (the next tick at the latest) takes the signal
again and reaches the same exit, as Linux's killable wait answers -EINTR
and the exit closes the files. A Terminate that `signal_deliver` already
consumed (a forced SIGSEGV) is posted again with the default action and
unblocked, as `force_sigsegv` does. Race windows `1481-selected-refused`
and `1481-landed-refused` (after a landed park) each force one refusal and require the pending signal, the attached FD and a
clean exit. Only a reap that loses the task's identity or FD table still
stops at the signal-exit invariant. The ordinary plain close path reserves its own slot in the same
way. Other transport waits use the ordinary stack save, which checks free
stack space only when it reaches the park.

## User memory ranges

A user access dereferences the user VA through the active TTBR0, which is
the right root only while the process the range was checked for is the one
running here. `UserReadRange[process]` and `UserWriteRange[process]` are
therefore made only under that process's `ProcessCurrent[process, Running]`
(GitHub issue #202), and they are affine: neither a field nor a global can
hold one, and a blocked syscall leaves Takibi code through its assembly
continuation, so no range survives a block and the rerun checks again. Both
hold under preemption, because the context switch restores the root with
the process. Boot probes ask `user_range_probe_*` instead, which answer
whether a root would admit a range without making one. A thread of the same
process may unmap the range between the check and the access; the copy then
faults and answers `EFAULT` (#2372, "Lock order").

## Connected sockets on a peer

`read` and `write` on a connected TCP descriptor are admitted on any CPU
(GitHub issue #581), and so is the rest of the socket group since #598.
Every `TcpConnection` field those two calls read or write is accessed under
the connection's owner. Ordinary connected scalar and vectored I/O,
`close`, replacement of a connected target by `dup3`, and the supported
connected `shutdown(1, SHUT_WR)` try the `TaskMutex` with a pin of the
descriptor's transport generation. On contention they register that generation, publish a wake
hint, retry the acquisition, then park with only the pin and the ordinary
continuation if the lock is still busy. The unlock releases the lock before
checking the hint while the pin still keeps the slot live. A pending hint
prompts a wake of waiters registered for the connection address and
generation. The scheduler rechecks registration when it publishes Blocked,
so an early wake causes the caller to retry. The internal wait defers signal
delivery to the syscall return boundary. Both target compilers refuse the
actual park call when placed inside a `preempt_off` block. The connection
receive-routing and retransmit paths continue to use their nonblocking
try-acquire entry.

On RPi5, the warm boot probe ran seven groups of 4096 uncontended
acquire-and-release pairs, with the standard 30000 kHz SWD loader and
54 MHz architectural counter. Excluding the first group, the
predecessor's median was 154.94 ns per pair (154.88 to 155.07 ns).
The first-try path with the packed wake hint measured 157.00 ns
(156.94 to 157.05 ns). The interval includes pin/unpin and the owner
match, without transferring network data or switching tasks.

Both targets keep a 192-byte TCP connection payload and 20 connections
per pool page. The hint uses the space recovered by grouping byte-sized
flags, and ppoll's `ready_state` (#2267) the space of a counter that moved
into a hole. The process record stays at 2496 bytes. Against the same-core
ext2 fixture alone (56c547776), the standard links add 4508 bytes to
llvm-size text on QEMU and 4468 bytes on RPi5. Initialized data is
unchanged. QEMU's aligned stack placement advances the start of usable
RAM by 32 KiB. RPi5's BSS starts one page later and is one page smaller,
with the stack and the start of usable RAM staying at the same addresses.

A child exiting through a framed syscall completes connected-FD cleanup
under the same wait protocol before destroying its descriptor table and
publishing its zombie state. The retained frame permits a busy connection
to park and resume with the original process and connection generation.
Generated exception-return hooks use their existing cleanup path.

Accept tries the pending connection lock once while holding the receive
capability. On contention it releases that capability and parks on NetRx
with the listener's original slot and generation. The retry checks that
identity before resuming the handshake. The boot contention probe checks
the real accept entry against its held connection, then reopens the exact
slot and generation after release. The linked implementation and probe
add 320 text bytes on QEMU and 304 on RPi5. Initialized data, BSS, usable
RAM starts and data/BSS symbol sizes stay fixed.

Compared with the previous links, framed syscall exit adds 976 text bytes
on QEMU and 944 on RPi5. Data, BSS and usable RAM starts stay fixed on both.
Both normal builds retain 192-byte connections and 2496-byte process
records. The standard QEMU bounded boot has identical accounting in all
22 pool rows. In isolated QEMU runs, a same-core holder observed the exact
generation's waiter blocked twice each for exit(42) and SIGTERM before
unlocking. The parent checked the child status and completed the HTTP
response. These runs exercise release and resume under contention on QEMU.

The acquire revalidates the slot before producing an owner, and the open
check happens under that owner. Receive and transmit additionally hold the
sole network capability, which is behind a
`Mutex`, so two connections serialize there. The stack-wide retransmit
chain is walked by take, filter and put back, so every walker -- a free, a
drain, an accept begin, an ACK pass, a record -- takes a borrow of that
capability (or of the received packet holding it), and a caller without it
does not compile (GitHub issue #837). Besides syscalls, two contexts may
hold the capability, and only when they can take it without waiting
(GitHub issue #846): the return to EL0 after an interrupt
(`kernel_irq_return_complete`, el0_irq_entry's after-switch hook, after
`kernel_process_stack_switch_complete`; a syscall return does not run it),
and the idle loop. Each runs
`tcp_retx_service_all`, which retransmits any connection's due segments
within a budget of four sends and 1 ms, takes each connection with
`tcp_connection_try_take` and skips one a syscall holds, and so never
waits on a lock while it holds the capability. A syscall still services
only its own connection's deadlines (#257). ppoll's scan takes no connection
lock on purpose -- it must not wait behind a receive -- and reads no field of
the connection: it loads `ready_state`, one atomic word that every owner
publishes just before the unlock (`tcp_connection_ready_publish`, GitHub issue
#2267), as a pipe's owner publishes `poll_state`. The read or write that
follows decides again under the owner. A pipe's poller sleeps through a locked
look and a named wake (`PipeWait.tla`, variant `poll`); a socket's poller has
no named wake, so that model does not cover it. Its sleep ends at every tick
instead, with a new scan, so an old word delays an answer by at most a tick.
Neither lock names a CPU, so routing the network interrupt elsewhere changes nothing
here.

The rest of the group, and what each relies on (GitHub issue #598):

- **Closing a connected descriptor** uses the same owner-based teardown in
  `close`, `dup3` over one, and an exiting process's reap. A framed `close`
  or connected-target `dup3` can park before editing the descriptor. The reference count is read
  under the owner. A shared descriptor is cleared before unlocking. The last
  reference retires the transport before clearing its descriptor. Two holders
  closing on two CPUs therefore serialize, and exactly one of them closes the
  transport. The count cannot rise under the owner, because only a holder
  can duplicate a descriptor. Before #598 the count was read before the
  owner was taken, and a peer exit's reap could race a close on core 0.
- **`shutdown`** closes the transport under the owner, as the connected
  write does. A holder that closes afterwards finds the connection gone
  and only clears its descriptor.
- **`bind`, `listen`, `accept`, `accept4`** run while holding the
  listener's claim (`unified_socket_claim` in
  `kernel/kernel/fd_table.tkb`): one call at a time per listener, for one
  syscall and never across a Block. A second CPU that finds the claim held
  waits for an interrupt and reruns. The claim covers the listener's port,
  its state and the pending handshake, which two processes sharing a
  listener through fork would otherwise interleave on. An accepted
  connection's open flag and buffer position are written under its owner
  before it is published.
- **`socket`** allocates a descriptor in the caller's own table and an
  object from the pool, whose lock covers the allocation.
- **`getpeername`, `setsockopt`** touch only the caller's memory.
- **`sendfile`** is an ext2 reader (counted at syscall entry, as `read` is).
  It writes through `uart_user_write`, the queue `write(1)` uses, which is shared by all CPUs under the console lock. It advances the file position only by the bytes
  the queue took.
- The socket evidence counters in
  `kernel/kernel/syscall_test_evidence.tkb`, and the listener-ready flag in
  `syscall_test_lifecycle.tkb`, are read and written under the process-run
  lock, since the fixture's own calls may now run on any CPU.

## Pipes on any CPU

A pipe (GitHub issue #1042, `kernel/kernel/pipe.tkb`) is read and written
from any CPU, and a pipeline's reader and writer usually run on two. Every
field of a pipe -- the ring, both ends' open flags and the waiting flag -- is
read and written under the pipe's own `TaskMutex`, taken through a linear
`PipeOwner` that a pin and the lock make together, and held across the user
copy. A readv or writev holds it for all that it moves at once, as Linux's
pipe_read and pipe_write (#638 R2, maintainer D31). A read waits only while
the pipe is empty; a write longer than the room goes on after each wait until
all of it is in (#1625). ppoll's scan reads no field: it loads `poll_state`, a
word every holder publishes before it lets go, as Linux's pipe_poll reads
head and tail; a scan that finds the pipe not ready waits only through the
locked look (`PipeWait.tla`, variant `poll`). The wait is the decide-then-sleep shape of #550, closed the same way:

- A read that finds nothing, or a write that finds no room, names the pipe in
  its own process record and sets the pipe's waiting flag while it still
  holds the pipe lock (`pipe_put_waiting`), then lets go and sleeps in place
  (`kernel_process_pipe_park`, `ProcessWaitReason::PipeIo`). A ppoll without
  a frame blocks on `ProcessWaitReason::Pipe` and runs again instead.
- Every change -- bytes consumed or produced, an end closed -- returns a
  linear `PipeChange` that only `pipe_put_changed` discharges, so a change
  that skips its wake does not compile. The changes that end a wait are the
  first byte into an empty pipe, a page of room in one that had less, and a
  close. Such a change reads and clears the waiting flag under the pipe lock
  and, when it was set, walks the process records under the run lock
  (`kernel_process_pipe_wake`): each record naming the pipe loses the name,
  and one Blocked on it becomes Ready and looks again. Another change leaves
  the flag alone (#2270).
- The Blocked publication asks whether a wake already took the name
  (`kernel_process_block_would_miss`); if it did, the call looks again
  instead of sleeping. `kernel/models/PipeWait.tla` checks this, and each of
  the three defects -- naming after the lock is let go, no re-check, and a
  flag that another change clears -- loses a wake there.

Lock order: the pipe lock (rank 30, the TaskMutex class) is taken before the
run lock and the pool locks (the IRQ level, 40), never under them, and no interrupt handler
takes it. An end is closed when its shared object's last reference goes
(`unified_object_release`), outside the refcount lock, so the close of a
descriptor on one CPU and a read on another serialize on the pipe lock.

An `AF_UNIX` socket (GitHub issue #2384) waits in the same way, on the pipe that
it reads. `accept` waits as a reader for the first connection in its queue, and
`connect` as a writer for room there, so the queue changes only with a
`PipeChange`. One that waits for room has no end of the listener's pipe: the
pipe's free wakes it, and it finds the record gone. The names of the sockets are a
list under a lock of its own (`pipe_name_lock`, rank 38), which is never taken under
a pipe's lock. `connect` by a path looks in it while it is still a reader of ext2,
since `bind` enters the inode in it as a writer of ext2, and so the inode is
the one that the path named. The references that such a socket holds on open files are
given back with no lock held, and not one inside another (`unified_files_drop`).

## Lock classes

Three, and the distinction is which contexts may take them.

- `Mutex` (`kernel/lib/mutex.tkb`) masks interrupts around a spinlock, so it is
  safe from both thread and interrupt context -- Linux's `spin_lock_irqsave`.
  Allocator-class locks are this, not because the mask is needed but because of
  NESTING: a pool lock is held across `page_alloc_contiguous`, so interrupts are
  already masked when the inner lock is taken, and taking a sleeping lock under
  a mask is the shape that hangs.
- `TaskMutex` (`kernel/lib/task_mutex.tkb`) does not mask. It exists for a lock
  held across a user copy or a frame transmit, where masking for the duration
  would bound interrupt latency by the longest such operation.
- `SpinLock` (`kernel/kernel/spin_lock_class.tkb`, #638 R2, maintainer
  decision D8 = D) does not mask either, and is for a short hold that never
  waits. Its guard carries a `PreemptOff` span, so preemption is off while it
  is held and a call that may reach `may_block` under it is a compile error
  (the `production-spinlock` Alcotest cases). The virtio used-ring, packet
  and RX-handoff slots, the RPi5 GEM ring, packet and
  RX-handoff slots, the xHCI ring, table and context slots, and every
  generated `dma_owner_*` slot (`lib/dma_fixed_record.ml`) use it. A
  `TaskMutex` is adaptive (`task_mutex_acquire`,
  `kernel/kernel/task_mutex_wait.tkb`, #638 R2): it spins while the task its
  lock word names runs on a CPU, with no bound, and otherwise registers under
  that owner's key, sets WAITERS in the held word and sleeps; a release that
  swapped out WAITERS wakes the key (`kernel/models/TaskMutexAdaptive.tla`).
  Since #1586 (maintainer D40) any process context sleeps in place, as
  Linux's `mutex_lock`: the task is found from the CPU, its EL0 frame at the
  canonical slot, and the sleep departs to idle, uninterruptibly. A caller
  with no task or no stack of its own (boot, idle, evidence probes) spins,
  counted by `RECORDED task mutex spin without task`; only those may take
  `task_mutex_acquire_frameless` (`scripts/allowed_callers.tsv`). Lock
  guards may be held across the sleep; `scripts/buildcheck_sleep_held_guards.py`
  lists the reviewed types. Scratch slots may be held across a lock sleep but
  not an event wait, and a pool whose slots are all held is slept on, not
  spun on (`kernel/models/SlotPool.tla`, sleep variants).
  One event wait also sleeps in place since #1957 slice 2b (D40 extended):
  ppoll with descriptors on an EL0 frame (`ProcessWaitReason::PollTable`,
  `syscall_ppoll_in_place`). It holds no lock guard or scratch slot across
  the sleep, only its linear `PollTable` of wait-queue entries, and it
  is interruptible: a walk, every tick and a signal end it
  (`kernel/models/WaitQueue.tla`).

Since #966 a pool or field lock that no interrupt handler reaches does not mask
either: the fd context, fd block and shared-object pools, the object refcount
(`GuardedFieldGuard`, a `TaskMutex`), and the TCP frame, retransmit-entry and
pin-sharing pools. On RPi5 the mask is the GIC priority register, an MMIO
write each way (about 20 ns per pair, #920), and these sit on every
fd-using syscall and every TCP segment. Three rules keep that safe, and the
build enforces each:

1. **No handler reaches it.** Each unmasked acquire declares `may_block`, or
   `no_handler_lock` where its holder holds the preempt count, so an
   `!{interrupt}` root that reaches one is a compile error naming the path;
   `scripts/check_lock_rank_wrappers.py` refuses an unmasked pool wrapper
   without it.
2. **It never nests inside a masking lock.** Unmasked locks rank below the IRQ
   level (rank 40) and masking locks at or above it (the same script checks the bands), so the
   compiler's lock-order check rejects taking an unmasked lock under a masking
   guard. That is lockdep's interrupt-safe/unsafe rule: otherwise core A holds
   the unmasked lock, an interrupt on A spins on a masking lock core B holds,
   and B spins on A's lock. The spare-stack cell stays masked for exactly
   this reason (it is taken under the run lock), as do the pools and locks an
   interrupt reaches (process, address-space backing, TCP connection, page
   allocator, run, console, ASID, profile).
3. **Nothing preempts the holder.** A holder can now take an interrupt, which
   only lengthens its hold while `KERNEL_PREEMPTIBLE` is 0;
   `kernel/lib/execution_model.tkb` asserts that. The rank-39 pools and the
   object refcount also hold the preempt count, from before the acquire to
   after the release (`preempt_lock_raise`/`preempt_lock_lower`, #1350), so
   after the flip such a holder cannot be switched off a core where a
   `PreemptOff` span's waiter spins for it. The script refuses a wrapper
   without the pair. The TCP frame Place and retransmit chain/retry locks
   also hold the count. Their `FrameGuard` and `RetxGuard` carry a linear
   `PreemptOff` span from before the short
   acquire until after the physical unlock. The span check rejects blocking
   calls while the guard is live. TaskMutexes held across a user copy or a
   completion wait do not hold the count.

A world stop's window cannot wait on one either: a peer that holds an
unmasked lock acknowledges the stop, but the stop's guard ranks at the IRQ level (40), so an
unmasked acquire inside the window is the same lock-order error.

#1071 extends this to the `Mutex`-based locks no interrupt reaches, which
became `TaskMutex` (rank 30, the band's floor, so they may still nest under
one another and under a TCP connection): the TCP connection frames lock, the
retransmit entry and chain locks, the GEM descriptor rings, the virtio used
rings and packet slots, the xHCI ring and context slots, and `InitOnce`.
`kernel_log_snapshot_lock` (#1159) is the same class: syslog holds it across its
user copies, and no writer of the ring takes it.
#1096 adds the compiler-generated `dma_owner_*` slots (the virtio-blk receive
buffer and the xHCI mass-storage DMA buffers): `lib/dma_fixed_record.ml`
declares their lock field `SpinLock` (#638 R2; before, `TaskMutex`), whose
acquire carries `no_handler_lock`, so an `!{interrupt}` path that reaches a slot is a
compile error (the "fixed DMA owner slot" tests in `test/test_takibi.ml`). The
process-image pool is unmasked too: the procfs snapshot now reads the resident
page count after the run unlock, from handle words copied under it, whose
generation makes a freed image read as 0 pages. The per-CPU exec-args slot is
gone (#1080). Still masked:

- the spare-stack cell. It is taken under the run lock (rank 40), at nine
  `scheduled_process_slot_remove` call sites, which is a lock-order error for
  a rank-30 lock; and `kernel_stack_owner_name` takes it on the
  stack-overflow fail-stop path, an exception context no blocking acquire may
  reach. Moving the park out from under the run lock would change all nine
  sites to carry the run out and still leave the fail-stop taker, so it stays
  a masking `Mutex` (#1096, 2026-10-26).

Both entry paths zero `.bss`, so a global mutex starts free.
`task_mutex_init` force-frees a lock and is for private storage before
publication. The QEMU and RPi5 build gates restrict its compiled callers
to the two reviewed TCP record initialization functions. Source review
binds their arguments to those records. A
raw atomic intrinsic call is a raw site under `--confine-raw-authority`
(GitHub issue #989), so `kernel/RAW_MINT_FILES` is the one list of files
permitted to make one.

## Lock order

`run -> fd -> pool -> page`, with `asid` a leaf. The scheduler's lock is the
outermost. Nothing takes an outer lock while holding an inner one.

The console lock (`kernel/printk/console_lock.tkb`, GitHub issue #663) sits
inside the run lock: whole output chunks are admitted, and the receive handler
echoes, under the run guard, and nothing is taken while the console lock is
held. The transmit interrupt lets go of it before it takes the run lock for
its wake; keeping it across the wake is the deadlock `kernel/models/ConsoleTx.tla`
finds (the NESTED variant). Nothing under it logs, since a Mutex has no owner
and a log call would take it again.

Two locks carry a RANK the compiler checks, rather than an order held by
convention (GitHub issue #466): `ext2_mutation` at 20 and `block_device` at
30, so a filesystem mutation may take the device lock underneath it and the
reverse is a type error. `kernel/fs/ext2/mutation_lock.tkb` is the outer one
and states why readers do not take it at all.

Every kernel function that takes a Mutex or RegionPool lock directly carries a
rank too, and
`scripts/check_lock_rank_wrappers.py` makes a function that calls
`region_pool_lock`, `region_pool_lock_saving` or `mutex_acquire` without one
a build failure (GitHub issue #789). The RegionPool wrappers
(`process_pool_lock`, `object_pool_lock`, the fd, TCP, address-space and
process-image pools) are rank 40 and `single_instance_lock`, each its own
class: each pool type has exactly one global, so taking the same pool while
its guard is live is a compile error -- the nested process-pool hold of
#672 would have been one. #745 dropped the process pool's rank silently when
it moved off IntrusivePool; restoring them found two more nestings, a TCP
pin-cost loop whose last-pin free re-took the pool it held and the PMU
interrupt reading the pid (process pool, 40) under the profile buffer (90).

The maps lock of an address space (`address_space_hold`,
`kernel/mm/address_space.tkb`, #2372) covers its table of maps, its program
break and its user descriptors, as Linux's `mmap_lock` with the page-table
locks. It is a rank-30 lock of the unmasked class with a preemption span, so
nothing in a hold waits: a file's page is read before the hold that installs
it. A user copy takes no lock and takes this one when it faults, whatever
rank-20 or rank-30 lock its caller has; under a masking lock (the run lock, a
pool) a user copy does not compile. fork holds the parent's for the walk of
its page table, and munmap for its whole range, so another thread's fault
waits that long; stack growth maps the whole gap to the fault in one hold
too. No constant bounds a hold, only the pages of a range. So a waiter is not
to have interrupts masked: an AMD64 holder also waits for every CPU to take
its TLB flush, and a masked waiter never does
(`kernel/models/TlbShootdown.tla`). The arm64 user fault runs with IRQs open
for this (`.Ldata_abort`) and leaves as a syscall does. A caught signal that a
return hook delivers unmasks in `signal_deliver`, and the hook masks again
before the restore. The places that still wait masked are the rows of
`scripts/irq_wait_sites.tsv`.
`kernel/models/SharedAddressSpace.tla` is the model.
Not enforced: exec, exit and the boot probes change descriptors without the
hold, because nobody else has the address space then, and the functions that
write a descriptor take no proof of it.

The lock of a descriptor table (`fd_table_hold`, `kernel/kernel/fd_table.tkb`,
#2372) covers the block chain, its entries and the `RLIMIT_NOFILE` pair, as
Linux's `files_struct.file_lock`. It is a rank-30 lock of the unmasked class
with a preemption span, and nothing in a hold waits. `openat`, `dup` and the
others take the lowest free number first, in a hold of its own: the number is
theirs from then on, as with Linux's `alloc_fd` and `fd_install`, and
`FdPlace`, which is linear, owes it back until an object is installed or the
number is given up. A lookup hands out the object's address and generation and
keeps no reference: each use checks them, and two lookups of one number can
answer from two files.

A call that works on an open file therefore resolves its number once
(`unified_call_file`, #2612): `lseek`, `fstat`, `ioctl`, and `read` and `write`
in their plain, positioned and vectored forms, and the input of `sendfile`.
One hold reads the entry and takes what keeps the file until the call ends: an
operation on an ext2 file's open file description, or a region pin on a
directory's or a procfs file's object. A close, `dup2` or `dup3` by another
thread takes the number out at once, the call finishes on the file that it
began with, as on Linux, and where that was the last number the call's own
give-back is the last release. What `UnifiedCallFile` holds is linear, so no
path drops it. The position path and the handlers of a directory or a procfs
file are not given the number; only the kernel's own frameless dispatch looks
an ext2 file up again by it.
`kernel/models/FdCall.tla` is the model. The held file takes no object
reference: record locks still go at the close. A call that is refused ext2
reader admission before it used anything is run again and resolves again.

Not held: pipes, sockets and terminals. A call that may sleep on one looks the
number up again after the sleep, and ends with `EBADF` when it was closed,
where Linux finishes it; what a close during a sleeping call should do is a
decision of its own (#2612). The other calls on a descriptor (`getdents64`,
`mmap`, `fcntl`, `ftruncate` and the rest) still look the number up once per
question.

An object is released after the hold that took its entry out, because the last
release of a file or of a pipe's end may wait. Not enforced: fork's child and the exit of the last user go
without the lock, because nobody else has the table then. `dup3` puts the copy
in and takes the old entry out in one hold (#2601).

fork copies the parent's table in one hold of it. Every step of the walk
starts at the first block, 16 descriptors to a block, so the hold grows with
the square of the number of open descriptors; preemption is off for it, and
the threads of the parent that open, close or look up a descriptor wait.

Ranks catch a nesting only through resolved direct calls; the order between
unranked convention layers above is still held by how the functions happen to
be written. `linux_user/intrusive_pool/pool_lock_check.tkb`
checks order between POOL locks only, in the tier that can afford to look, and
its table is finite -- which is why a lock that is not a pool's must use
`mutex_acquire` directly rather than `pool_lock_acquire`, whose tag registers
an entry and pushed real acquires out as untracked once.

## Before adding a lock

1. **Ask whether it is shared at all.** Three of eight candidates were per-core
   state stored as though global; a lock would have made two cores agree on
   something that should have two answers. `execution_here()` and the per-core
   address-space slot are the shape that replaced them.
2. **The MMU-off window cannot lock.** `spin_lock` is `!{requires_mmu}` because
   AArch64 has no exclusives on Device-typed memory, and everything is Device
   until the MMU is on. Locking a boot-reachable subsystem is a build error
   naming the call chain. Give that window a `_boot` entry point; it is correct
   as well as forced, since it runs before PSCI has started a second core.
3. **Put the lock in its own global, never as a field of an `align(16)`
   aggregate.** An 8-byte field at the front shifts every array behind it to
   8-mod-16 and LLVM may then emit a 128-bit store the MMU-off window cannot
   use. A container whose VALUE is the first field is safe, because it inherits
   the payload's alignment.
4. **A lock without a probe is not done.** A lock added correct-by-audit
   changed nothing any lane could see, because the second core never reached
   the subsystem. See "Contention probes" below.

## Binding a lock to what it protects

A comment saying "this lock protects that global" is not checkable, and on one
core it is true and unfalsifiable in the same breath. Two mechanisms make it a
type:

- `LockedCell(T)` (`kernel/lib/locked_cell.tkb`) -- one value beside one lock.
  The value is a private field of a struct declared in that file, so no other
  file can name it; the only accessor needs `borrow LockedCellGuard[id]`, and
  the pointer it returns dies with the guard. The embedded no_copy Mutex
  also excludes typed bulk operations and byte views of the whole cell.
  Ordinary payload-only bytes remain usable through the guarded accessor,
  subject to the payload's type and the guard's lifetime.
  locked_cell_record lends a struct value as `&mut` under the same guard, for
  a value whose parts are passed on. Each access inside the file is checked
  too: the value is `guarded_by(lock)`, and the guard's type says
  `guards(LockedCell.lock)`. The `unsafe`
  locked_cell_take_unlocked returns `LockedCellUnlocked[id]`, for boot and
  terminal reports: it holds no lock and is no proof of masked interrupts.
- Private `guarded_by(lock)` fields plus `GuardedFieldGuard[&lock]` -- one
  lock covering fields of every object in a pool. `guarded_ref` checks the
  declared lock identity, including inside the declaring file; a guard from
  another lock is refused. Aggregate copies, typed bulk access and byte views
  of protected storage are refused too. No lock word is added per object.

`private` alone is per FILE. For `LockedCell`, the accessor's module boundary
is part of its trusted implementation. For `guarded_by`, the field declaration
is enforced inside that module as well. The mint still has to acquire the
lock that its guard type names; the type does not prove the lock algorithm.

Counters in these cells store how many values have been HANDED OUT rather than
which value comes next, so `.bss` zero is already the correct initial state and
no initializer is needed. That is not tidiness: the alternative is a lazy
initializer, and a lazy initializer is what raced before the lock existed.

The UART receive registration is a `LockedCell(UartRxHandler)`. Registration
and snapshot selection take its IRQ-safe rank-40 guard; delivery calls the
copied function after releasing it. A callback can therefore register a
successor. Replacement does not wait for a previously selected callback to
finish: its code and referenced resources must remain live. Current callbacks
use permanent code and kernel storage; no dynamic reclamation or code unload
is provided. The cell starts with `uart_rx_discard`, a value the compiler puts
in the image (`locked_cell_initial`), so no boot code writes it and no core can
read a null handler. Value and lock word are in `.data`, which every loader
copies in with the image; only `.bss` is cleared at entry.

## Liveness proofs for pooled objects

Every kernel pool is the built-in `RegionPool`. A process record is Held for
its process's life (GitHub issue #745): `region_probe_held` hands out a linear
`RegionHeldView` while the slot is Held under the generation the caller
names, and the record accessor borrows it, so a record reference cannot
outlive the proof. (`linux_user/intrusive_pool/intrusive_pool_lib.tkb` keeps
the older `IntrusiveSlotView`/`IntrusiveOwner` shape for its shape tests.)

This is the at-view discipline: the VALUE (a handle) stays copyable and
storable in a tree, while the PROOF remains linear, including inside a
compiler-checked linear struct; dereferencing requires the live proof. Ownership is the wrong tool for a process tree, which needs
many non-owning references to one record; proof-separation is not.

The old unproven payload accessors are retired. Every maintained payload
reader keeps its owner or view, transfers the loan to a stronger authority,
or copies values before ending the view. The source gate rejects any renewed
call to either legacy escape name.

A process record view is taken under the pool lock and either read inside it
or transferred to the run guard, the running process or its owner -- the
authorities under which a record is never reaped -- before the lock is let
go. A slot-only walk (`region_pool_first_unproven`) answers for whoever
occupies a slot; it names the occupant's generation (`region_held_at`) and
every read probes again under the lock. Stopped inspection instead needs
MachineStopped, preserves that authority in its loan, and refuses busy
metadata before traversing it.

## Reporters must not take locks

A reporter that can block cannot report the deadlock it is in. The diagnostic
ring, the crash trace ring, the retained log and the DDB read path are all in
this class. They use per-CPU storage plus release/acquire publication. A
returning DDB refusal can make one nonblocking try for the console guard
before printing, then falls back to the diagnostic ring on contention.

This is not local caution. Linux moved printk to a lock-free ringbuffer so
printing from NMI, panic and kdb contexts cannot deadlock, and keeps
`bust_spinlocks()` so an oops can pass a console lock. NetBSD's DDB reads every
kernel structure through `db_read_bytes` and takes nothing, after stopping the
other CPUs by IPI; its `machine cpu N` refuses to inspect a CPU it has not
stopped. FreeBSD makes every mutex a no-op under `SCHEDULER_STOPPED()`. All
three accept that a structure read mid-update prints garbage: the read is
best-effort, non-deadlock is absolute.

The crash trace ring uses one GLOBAL atomic sequence with per-CPU storage,
unlike the diagnostic ring's per-CPU sequences, because on two cores the
interesting version of "what was the kernel doing when it died" is the
interleaving.

Ordinary kernel log lines from every CPU go straight into the lock-free
retained log ring (#613 slice 5, kernel/models/LogRing.tla): each CPU stages
its line in its own static buffer, reserves and commits it at the newline,
and then admits the whole line to the shared UART queue under one console
guard, with its optional wire boundary. A terminal chunk cannot enter in the
middle of that line. A record the ring could not take is counted and reported
by sequence, and the line still reaches the UART. Fatal and DDB paths bypass
this channel and never wait for it.

Userspace terminal output on every CPU appends to one queue under the console
lock, with room measurement, ONLCR encoding, enqueue, FIFO drain and TX interrupt
mask update in the same section. The guard is IRQ-masking and innermost under
the process-run lock. A process's successive writes preserve their accepted
chunk order across CPU migration. Concurrent writers may interleave between
bounded chunks, not inside an admitted chunk or a CR/LF pair. A writer that
cannot admit any byte waits on UartTx on any CPU; the room recheck and wake scan
are under the run lock, and the drain releases the console lock before waking.
The maintained peer writer verifies peer/core0/peer migration and an alternating
parent/child sequence on distinct CPUs, with getcpu bracketing each real write.
It then writes seventeen 63-byte lines, reports the actual first count, and
retries until all 1071 input bytes are accepted. Common views compare the
ordering sequence, all seventeen lines and the completion verdict on both
platforms. A kernel log verdict crosses a separate channel and need not follow
the last terminal record physically.

The UART-BREAK DDB lanes retain the peer writer with
`kernel_ddb_console_test_enabled`, then arm `kernel_ddb_console_hold_armed`
only after the ordinary UART wake and other prerequisites. The writer sleeps
until that late arm. Outside the process-run guard it takes the real console
guard, publishes its held phase, and waits for a world-stop request, the
physical UART BREAK flag, or a five-second recovery deadline. The release decision is published before unlocking restores its IRQ state,
so a pending stop can park it without hiding that decision. Complete world-stop
and the actual unlocked mutex confirm the release.
The deadline prevents a fixture from abandoning a lock; it is not a latency
verdict. Ordinary boots exit the writer after its ordering verdict.

QEMU stops at the peer's hold checkpoint and independently reads both the
phase and actual mutex word before injecting a real serial BREAK while the
CPUs remain stopped. It then resumes the CPUs and requires complete world-stop,
DDB inspection, queue restoration and workload resume. The board arms after
its newline wake, waits for the holder's polling UART marker, and requires
either the holder's physical BREAK observation or DDB's held-at-entry
observation, as well as release and resume. A deadline-only release does not
satisfy the board witness. No ordinary terminal ring or DDB ring rendezvous
remains. Kernel log lines are a separate stream that writes the retained log
ring directly from every CPU.

This tests a finite holder. UART BREAK is IRQ-dependent, but reaches any
online core. DDB's world stop escalates to the pseudo-NMI SGI above the GIC
priority mask (GitHub issue #920), so a peer masked in a lock or hung in a
handler is stopped too. DDB never waits for a lock (`debug_stopped`); a
peer with DAIF.I set for good can prevent a complete stop. Without all
required acknowledgements DDB refuses shared-state inspection. Busy/Partial
refusals print only after a single successful console try-lock. Otherwise
the existing IRQ-safe diagnostic ring retains the stop words and, for a
partial stop, its acknowledged mask for a later DDB `events` command or
external inspection. The fixed per-CPU tail can overwrite old records.
An independent exception-based entry route is outside the maintained
debugger guarantee.

Terminal input (GitHub issue #547) goes the other way: the RX interrupt is
routed to core 0, and the reader may be on another CPU. One lock orders it,
the process-run lock that publishes Blocked:
- the interrupt holds it across its search for a Blocked UartRx reader and,
  when none takes the byte, its push into the receive ring;
- a reader takes a byte out of the ring under it;
- a reader about to sleep looks at the ring once more inside
  kernel_process_block_reserved, in the critical section that publishes
  Blocked, and runs its read again if a byte is there.
So for any byte and any reader, either the interrupt comes first and the
reader's later look sees the byte, or the reader's Blocked comes first and
the interrupt finds it. The lock's release and acquire order the ring's
contents between CPUs; the ring's own fences are compiler-only. #546's look
with local interrupts masked stays as a cheap early exit, since a local mask
cannot hold off an interrupt taken on another CPU.
Termios settings and canonical editing use the same guard. A canonical-to-raw
change wakes retrying readers if buffered input becomes readable without a
new interrupt. Whole user-output chunks are admitted under this guard too,
so TCSETSW cannot apply between a peer's settings snapshot and publication.
Echo operations and the tagged TX queue are covered by the console lock
(which masks interrupts, as the bare mask it replaced did); a signal flush
cannot interrupt a debug-record peek/retire pair. Terminal producers on every
CPU append to the same queue under the guard. Single-word atomic
publication carries output pause and input-throttle requests to TX paths
that cannot acquire the process-run lock. See `TERMINAL.md`.

Flow-control column/wire-last accounting remains an accepted-output
prediction. Queue admission and echo admission advance it; a signal flush
has never rolled it back. Each changed flow request keeps that same
accounting even if a newer request coalesces its physical byte away. A
configured CR STOP followed by printable START therefore preserves the
existing cursor prediction; it does not claim both control bytes reached
the wire. A zero control byte acknowledges the desired state without a
pending FIFO byte or a NUL. The shared pre-IRQ boot probe exercises real
settings, request, queue, flush and retirement APIs; it does not transmit
fixture bytes. The ordinary termios lane checks actual UART delivery.

`/bin/peer-tty` is the admitted reader on the secondary. The deterministic
`peer` mode of kernelcheck-uart-wake-qemu uses gdb to hold CPU1 after the
reader's last lockless look. It starts `/bin/peer-spin` first, waits for its
CPU-1 affinity confirmation, and requires the reader to revisit the blocking
window; the init-managed HTTPd can sleep in `accept` and cannot supply this
contention. While the reader is held, CPU0 alone takes the RX
interrupt and pushes the byte, and then both CPUs run. The reader has to come
back for the next byte. The UART-BREAK DDB lane breaks in while that reader
is asleep on the secondary. DDB's live wait graph must then show exactly one
uart-rx waiter, and `ps` must show it Blocked on UartRx under a shell that
waits for a child. After `continue` the same reader takes its typed line.

## Stopping the other cores

`kernel/lib/occupancy.tkb` also owns the machine-wide `WorldStop` controller.
An initiator publishes a stop request, and each platform sends GIC SGI 1 to
every other active CPU. The SGI handler acknowledges in its own per-CPU word
before entering a holding spin; release clears the request and every held CPU
returns through its interrupted frame.

A successful request returns a linear `WorldStopped[controller]`. Readers that
substitute machine quiescence for a lock accept that type, so a request which
did not stop every target cannot call them. A bounded incomplete request
returns the distinct linear `WorldStopPartial[controller]`; it records which
CPUs acknowledged only so release can remain mandatory, not as inspection
permission. A nonblocking test-and-set gate refuses concurrent initiators
without changing the owner's identity. Each request has a fresh nonzero
generation, and an acknowledgement must match it. A handler leaving an older
request cannot acknowledge a new stop or remain held by it. Generations never
wrap: exhaustion refuses subsequent requests.

The maintained contention lane proves the distinction on QEMU and RPi5. Its
positive phase stops the live secondary through the real SGI, observes that
its timer count stays fixed, and resumes it. Its negative phase suppresses the
test notification to make that same live CPU deliberately fail to acknowledge;
only a partial token is produced and the guarded inspection count stays one.
It also repeats sixteen immediate stop/release pairs with the online peer,
checks nested requests are refused, and injects a stale nonzero acknowledgement
into a private controller to prove it cannot mint a complete token.

## Contention probes

A probe lives in `kernel/kernel/*_contention_evidence.tkb`, is armed by the
platform init, and is driven from every online peer's idle loop in
`kernel/kernel/idle.tkb` (GitHub issue #756; core 1 alone
before). Per-core state is one word per core: `PeerRound` for a barrier
every round, `PeerTally` for counts and inside-the-run levels
(`kernel/lib/peer_round.tkb`). View lines name "every peer" rather than a
number, because the lanes may differ in core count. Rules learned by getting each one
wrong:

- **The detector uses the probe's OWN atomics**, never a counter on the racing
  path. A counter being measured loses increments to the race it is measuring,
  and two racy counters losing the same amount report success.
- **Both cores need work OUTSIDE the critical section**, or the measurement is
  of a monopoly. A locked phase that reports the second core completed one
  round to the first core's 4096 has proved nothing.
- **Two-sided where the race can be produced**: phase 1 unlocked must SHOW the
  defect, phase 2 locked must not. A probe with only the locked phase goes
  quietly green the day the window stops reproducing.
- **The start is a TWO-WAY handshake, and one half alone is worse than none.**
  The secondary completes one round, publishes it, and then waits for the
  primary to have run one of its own; the primary waits for that completed
  round before starting. Neither core can finish its work before the other has
  begun, which is what makes the reported overlap an arrangement rather than a
  hope. Each half was tried alone and each failed differently: waiting for a
  completed round without holding the secondary back hands it a head start and
  closes the window phase 1 needs, and letting it announce itself without
  holding it back lets it run every round and leave -- and an `active` flag is
  a LEVEL the secondary clears on its way out, so a primary polling that level
  reports a core that did all of its work as a core that never arrived.
  A probe whose verdict is about a primitive's GIVE-UP path rather than about
  overlap needs neither half: `kernel/kernel/occupancy_drain_evidence.tkb`
  has the second core hold the region open and keep holding it, so the drain
  it is testing cannot succeed whatever its bound is, and the counts come out
  the same on QEMU and on the board.
- **A window narrower than a scheduling slice wants a RENDEZVOUS, not more
  rounds.** `kernel/kernel/pool_walk_contention_evidence.tkb` needs a walk to
  be holding an address into a chunk at the instant that chunk is released.
  Chased statistically it cost 12.4 seconds of boot time per 2048 rounds --
  enough to break an unrelated network self-test in the same boot -- and still
  never landed once on RPi5 across two boots. Stopping the walker at the
  boundary and holding it there until the other core has released the chunk
  produces the same hazard every round on both targets, in 64 rounds. The rule
  generalises: when a probe finds itself tuning round counts against a
  deadline, the window is telling it to synchronise instead of to spend more.
- **Every wait is bounded by the counter, never by a spin count.** A spin
  bound is a duration only if this core's speed is fixed, and on a busy host
  4096 empty iterations expire before the other core has been scheduled at
  all. `read_cntfrq()`-derived windows are the same duration on both boards
  and on an emulator.
- **Only core 0 gives a probe up; a peer waiting for core 0 has no window of
  its own.** Core 0 waits for the peers one after another, each on that peer's
  ticks, so a peer that arrived first may correctly wait several windows. A
  private window there expired first on a loaded host and failed the console
  probe with every core healthy (GitHub issue #854). `peer_await_primary`
  (`kernel/lib/peer_round.tkb`) waits for core 0's word or for `armed` to be
  cleared; core 0's own waits are the counter bound, and every core 0 path must
  publish the word or disarm.
- **Make phase 1 reproduce the race, rather than hoping it does.** Whether the
  window opens is otherwise a property of the machine the boot landed on, and
  a probe that reports `failed` because a host was busy sends its reader to
  the wrong subsystem. Two answers, in order of preference:
  1. **Split the production read from its write-back and rendezvous both
     cores between them**, so the unlocked phase loses exactly one update per
     round by construction. `kernel/kernel/freelist_contention_evidence.tkb`
     and its pid sibling do this; it costs a test-only begin/commit/cancel
     escape in the primitive being measured, which is linear so every path
     commits or cancels, and it is worth that where the racing window is one
     word.
  2. **Retry phase 1**, bounded by attempts and by a wall-clock budget, where
     splitting the primitive is a larger change than the flakiness has
     earned -- `schedule_contention` claims a whole state transition under
     the run lock. Report only the attempt that is reported, so a view
     comparing exactly still sees one stage line, and print the attempt count
     so the cost is visible.
- **Print the counts on every exit path**, including the give-ups, and say
  WHICH term of the verdict went false. A run that could not set itself up
  otherwise looks identical to one whose counter raced, and one word covering
  "the lock leaked", "the race did not reproduce" and "one core never ran"
  sends the reader to the wrong subsystem -- only the first is about the
  kernel.
- **The verdict needs a term that is FALSE when the probe did no work, and
  that term has to be asserted rather than printed.** Printing it is what
  keeps failing: `pool_walk_contention`'s first draft reported a clean run
  over `steps=0` -- 2048 walks and not one slot visited -- and the number was
  on the screen the whole time. It became a real verdict only when the probe
  compared it, as `met != POOL_WALK_ROUNDS` returning false. The same term
  under other names: `overlap > 0` in `asid_contention_evidence.tkb`,
  `primary == CONTENTION_ROUNDS && secondary == CONTENTION_ROUNDS` in the
  pool probe. Pick the count that goes to zero when the probe never ran, not
  the count of what it found: a probe that legitimately finds no duplicate
  still walked, and it is the walking that has to be proved. A verdict that
  cannot tell "the property holds" from "I never looked" is worth less than
  no verdict, because it is read as the first.
- **A probe that destroys what it raced for must wait for the other core to
  have LEFT**, which `kernel/lib/occupancy.tkb` makes a linear value rather
  than a flag.
- **A probe that allocates a process record needs
  `scheduled_process_table_init()`, not `scheduled_process_pool_init_for_probe()`**:
  the pool-only call leaves three other slot-keyed tables holding a previous
  life's state.

The verdict rule above -- assert a term that is false when the probe did no
work -- is not a build check, and that is a judgement rather than an omission. The scripts side of the same defect is mechanised -- every
`scripts/check_*.py` reports through `scripts/pass_line.py`, which refuses to
print PASS when a count the verdict rests on is zero, and
`scripts/check_pass_line_counts.py` enforces that no check goes around it.
The probe side does not reduce the same way. It would have to decide two
things a pattern cannot: which of a probe's several `return false` paths is
the verdict rather than a give-up, and which statics the SECOND core
increments, which means following `kernel/kernel/idle.tkb`
into each probe's entry point and tracking the atomics it writes across
files. The shapes in the tree are genuinely different -- a trailing
`return advanced == calls && overlap > 0`, a chain of guards ending in
`return true`, a two-phase verdict split across a helper called twice -- so
the obvious cheap approximations produce false positives on correct probes
today, which is the failure mode that gets a check disabled.
`scripts/check_probe_entry_gates.py` is mechanised instead because its rule
is a forbidden token in one recognisable loop, not a relation between a
variable and another core's writes. Revisit this if the probes converge on
one verdict shape.

## What QEMU cannot tell you

Treat any QEMU concurrency result as a lower bound. Measured differences on the
same binary:

- spinlock fairness: RPi5 gave one core 4096 rounds to the other's 1; QEMU gave
  4096 to 4110, because its round-robin vCPU scheduling supplies a fairness the
  hardware does not.
- probe overlap, measured on one binary across both targets: `asid` 11 on RPi5
  against 2035 on QEMU, `fd refcount` 14 against 2038, `page` 31 against 2048,
  `pool` 161 against 4082. Two orders of magnitude, and it is the same code.
  This is the live form of the older note that a lock's second core reached 18
  rounds of 2048 on the board where QEMU reported the full 2048.
- the probes that DO agree across targets are the ones that stopped leaving it
  to chance: `freelist` and `pid` rendezvous inside the production read/write
  pair, `schedule` runs 4095/4096 either way, and
  `pool_walk_contention_evidence` reports an identical 64 of 64 on both. A
  synchronised probe measuring the same number everywhere is evidence that the
  synchronisation works, NOT that the two machines are alike -- the bullets
  above are what they are actually like. Read a matching pair of numbers as a
  statement about the probe, and a diverging pair as a statement about the
  machine.

The freelist double hand-out used to be quoted here as 1349 on RPi5 against 3
on QEMU. That measurement is gone rather than merely old: `df06fc8` made that
probe force the collision at a rendezvous, so it now reports 4096 on both and
no longer measures the gap at all.
- MMU-off exclusives are not enforced by QEMU at all.

## Console lock measurements

The bounded boot workload reports `console lock: acquisitions=... contended=...
acquire_ticks=... acquire_max=... hold_ticks=... hold_max=... cpus=...
tickfreq=...`. Counters are protected by the same console lock. A contended
acquisition means its first atomic try actually failed; it is not a racy
observation of a busy word, nor a count of every retry. Acquisition duration
runs from the clock read before IRQ masking to the clock read after acquiring
the word, including the helper and clock overhead. Hold duration runs from
that latter read to the read before release bookkeeping and unlock; release
and IRQ restoration overhead are excluded.

The window starts at the shared test driver, after startup contention probes,
and ends after the bounded interactive workload. Starting the window's own
hold is excluded. The ending snapshot acquisition is counted, but its hold
is excluded; reporting takes place after releasing the guard. The late
artificial DDB hold is outside the window. The CPU mask and counter consistency
are functional checks on both platforms. Durations are observations only on
QEMU; physical timing evidence comes from RPi5. Maxima are observed samples,
not worst-case bounds or a guarantee of IRQ-independent debugger entry.

## How a task reaches current

`execution_state` is a private-field `per_cpu` store indexed by `CpuHere`.
`kernel_process_current_read` takes (live, handle) once inside a
`preempt_off` region and returns a closed variant; the snapshot stays valid
because a running task's own current does not change when it moves. Idle
carries no handle. Placement writers publish the PID under the same run hold, so
trace observers never index another CPU's execution state. It is one word, the PID
plus one, and 0 says none, which distinguishes the valid boot PID 0 from absence,
including BSS-initialized inactive CPUs. Publication is always maintained and can perform a pooled PID
lookup even when tracing is inactive.

Crash and DDB entry use the reviewed exception-only manual `CpuHere`
constructor. Its physical location permits private-field construction; exact
compiled-call and function-value confinement permits only the reviewed
exception callers. This is a trusted mint, not a scoped `preempt_off` loan
or a language proof of physical nonmigration. The debugger reads the same
published PID words with the machine stopped. A stopped peer may hold the run
lock and may have been stopped inside a change; each word is then the state
before or after that change, never a mixture (#2562), so the stop handler copies
nothing of the scheduler. `scripts/check_current_task_reads.py` lists each direct
reader of the handles.
A snapshot does not survive a call that can reap a process: the compiler's
handle invalidation rule makes the caller read again.


## Retained exception CPU diagnostics

The stopped-root, guarded memory-access recovery, terminal capture flag and
crash capture/reader scratch stores are `per_cpu` and use the same approved
exception-only `CpuHere`. The stopped root is published by its owning CPU
before the stop acknowledgement and retired after the pen exits. Atomic
sequence metadata detects an unsettled or retired root, but only a borrowed
complete `MachineStopped` permits reading peer fields and walking that frame.
A partial stop does not become complete authority through sequence freshness.

Crash capture parks recursion before any payload write and publishes once
per CPU per boot. A separate compiler-published flat mirror serves GDB and
peer reporters. Each reporter checks the copy result before reading its own
CPU scratch. Busy/Partial stop reports keep the cached console subset; they
do not inspect shared pooled state or peer frames. This retains a fixed
three-copy payload cost described in `docs/EXCEPTION_CPU_SPACE.md`. The
claimed-PID fixture now injects the selector value beside a real stopped-peer
walk instead of modifying the peer CPU store. The exact publisher/reader and
alias policy is build-checked; it is not a general proof of manual authority
lifetime or arbitrary control flow.
## Root activation authority

An activation entry takes the actual current Running authority or a retained
scheduled-process owner with the same allocation generation's Running
reservation (`ProcessReserved`).
The permanent boot-root entry takes no process authority and can select only
root 0. A root rebuilt from a saved slot word is data for table inspection,
not an activation permission. Root 0 is also a valid kernel thread's root;
its process generation is distinct from both PID 0 and the permanent-root
entry's index 0.

The entry module keeps an erased private `RootHeld[source]` view, indexed by
that retaining allocation generation, within eight small adapters. The root is
derived from the same authority in the adapter. Exact compiled caller rows
confine the mints, installation helpers and MMU leaf; a source check closes
the adapter bodies against extra calls or substituted roots. These are
trusted source-association checks, not a proof of arbitrary control flow or
physical page-table lifetime.

A prepared activation carries both its root-slot identity and the retaining
process generation. Commit re-borrows the actual current authority or the
same owner and reservation and checks the saved root's slot and backing
address/generation against that authority's root before installation. It
still validates backing liveness, and takes a new ASID if a rollover made the
root's old one void (#1738). Image commit
wrappers preserve the must-use Invalid/Activated result; only Activated emits
the activation trace, and every scheduler caller matches both outcomes. The returned token
or a returned erased view alone is not a retained borrow. Borrowed reap
teardown requires Reapable state of the same generation and invalidates live
owner-derived record loans; its owner remains alive until record removal.
The existing typestate transition mints and current/root association remain
trusted. PTE mutation and root release are separate ownership boundaries.

User L3 retirement keeps detached table pages in a bounded local batch.
The parent descriptor stores complete before the batch's walk-cache-inclusive
ASID invalidation, whose completion precedes allocator reuse. The reaper's
lifecycle handoff excludes ordinary execution and current-root walks. The
departing CPU installs another root before releasing stack ownership, and
the reaper exclusively takes that generation from Exited to Reaping.
A reap runs with interrupts masked, so it does not take that walk (#2738): a
root that a reaping process left is loaded by no CPU, and
`RootLeft` in `kernel/mm/address_space.tkb` says so by value. Its number is
invalidated once, before anything is given back, and a port that flushes
other CPUs by interrupting them has nothing to send for it. That no other CPU
kept the root across its own handoff is trusted; `TlbShootdown.tla`'s
`loadedroot` shows what breaks without it.
A stopped crash walk runs under complete machine-stop authority. Image
cleanup and allocating clone rollback retain their own execution or
construction authority. The invalidation does not drain software readers,
and the common release helper still relies on its caller to exclude them.

Synthetic root probes retain real owners with Running reservations while
using their roots; they do not mint a current witness from a slot word.
These probes allocate before ordinary dispatch opens. The image probe takes
the scheduler's activation path; the low-level root probe keeps its existing
direct early-boot path and activation/access preemption spans. Reaper and
exec-return restoration derive current authority anew rather than turning
a saved root snapshot into permission.

Image mapping is a separate operation: `process_image_map_in_root`
and `process_image_map_ext2_in_root` pass their explicit target through `process_image_map_current` and page
installation, while pair mapping carries the same target through both ELF
plans. `ProcessImagePages.root` retains that target for install, unmap and
mapping inspection. Activation authority does not substitute the current
root for this explicit image-loading target.

The boot root fixtures retain real owners and Running reservations. Their
owner/slot adapters and the legacy fixture slot-release entry have exact
compiled caller sets: ordinary code cannot decode a retained owner to a slot,
free it through that fixture entry, then reuse the owner for activation. The
source policy also holds those table premises closed. This is confined caller
evidence, not a general proof of record reclamation or arbitrary changes in
the reviewed allocator and fixture bodies.
