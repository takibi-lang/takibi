# WaitInterrupt producers and same-CPU starvation (#1677)

`SyscallAction::WaitInterrupt` (dispatcher code 6) makes the EL0 entry wait
with `wfe` and run the syscall again without giving up the CPU. The kernel
does not preempt EL1 (#1626), so a producer whose rerun waits for a process
that is Ready on the same CPU never sees it run. #1647 found one (the
refused ext2 poll reader) and turned it into a block
(kernel/models/Ext2PollReader.tla). This note audits every remaining
producer in kernel/kernel/syscall.tkb as of addbb2155.

Two facts carry the arguments below.

- F1: a process whose stack the CPU owns is released on that CPU's next
  switch, before the incoming process is marked as owning it
  (process.tkb, the switch tail; `kernel_process_stack_interrupt_depart` on
  an interrupt into idle). A process running on CPU c therefore never sees
  a sibling's stack still owned by c.
- F2: a function whose effects lack `may_block` cannot switch away; the
  compiler refuses a call that would add the effect without declaring it.

| Producer | What the rerun waits for | Can it be a Ready process on this CPU? |
|---|---|---|
| UART read, `SyscallIoResult::InterruptWait` (syscall_read_uart) and its forwards (vector read, connected vector stop, readv) | a byte, when there is no current process slot | No. It is reached only when `kernel_process_current_slot()` is invalid: no scheduled process is current, which is a boot-time probe with no frame. A syscall from EL0 has a current process and takes the UartWait block instead (#583). |
| ppoll on stdin, `return SyscallAction::WaitInterrupt` after the delivery setup | a byte, when there is no current process slot | No, the same condition as above; with a slot it blocks (UartBlockDelivery::Read). |
| ext2 reader admission with `MaybeFrame::NoFrame` (both the poll and the waiting branch) | the end of an ext2 mutation | No process: NoFrame is only a boot probe calling the dispatcher (frame_ref.tkb, `maybe_frame_from_entry`), and the probes read the action code once and do not rerun. With a frame, #1647 made the poll branch block and the other branch waits under the reader-wait protocol. |
| bind/listen/accept, `KernelListenerClaimResult::Busy` | another CPU to release the listener claim | No. The claim is taken and released inside one call of `syscall_{bind,listen,accept}_claimed`, none of which has `may_block` (F2), so its holder runs to the release without leaving its CPU; that CPU is not this one, which is running the waiter. |
| wait4, `zombie_stack_held` | the exited child's CPU to leave the child's stack | No. By F1 the owning CPU is not this one, and it releases the stack at its own next switch or interrupt into idle, which this CPU does not gate. |
| wait4, `ProcessChildZombieResult::Missing` | nothing: the zombie seen under an earlier hold was reaped since | No dependency. The rerun decides again and blocks, returns, or reports ECHILD. |
| exit of a child, `kernel_syscall_exit_current_process_maybe_frame` | (none) | No longer a producer: since #592/#609 an exit with no successor idles (`ExitSwitch::Idle`). The `WaitInterrupt` arms that restore a taken signal are kept for the variant's exhaustiveness only. |

No producer waits on a process that can be Ready on its own CPU, so none is
converted and no model variant applies (the issue asks for one only where a
producer can). scripts/check_wait_interrupt_sites.py holds the reviewed
producer table: each entry carries this answer, and an unlisted producer,
a stale entry or an entry without the answer is refused.
