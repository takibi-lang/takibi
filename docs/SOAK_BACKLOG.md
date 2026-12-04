# Soak backlog

Situations that a few-minute `make allcheck` almost never meets, collected
for the continuous soak that will run them against the latest HEAD on
dedicated hardware (GitHub issue #702). One row per situation. This file is
an index: the reasoning and evidence for each row live on its issue.

A soak finds; a deterministic lane closes. A row here is not coverage. When
the soak finds a defect, that defect still gets a lane that opens its window
on every run before its issue closes (#584). The column "Today" says what the
short suite does instead, so the gap between the two stays visible.

Add a row when a lane has to approximate a situation it cannot produce
naturally -- by stopping a core in GDB, setting a flag, or forcing an
ordering -- or when a failure is understood to need hours of load to recur.

| Situation the soak should meet naturally | Today | Issue |
| --- | --- | --- |
| A peer holds the console lock while it keeps running (IRQs masked), and a UART BREAK arrives; DDB must enter and report without that holder stopping | the DDB lane arms `kernel_ddb_console_hold_armed` from GDB and stops the holder at `console_ddb_hold_checkpoint`, so the holder is frozen rather than running | #701 |
| Process churn on four cores: fork, exec, exit and reap interleaving with wait4 and signals, for hours | `kernelcheck-race-window-*-qemu` lanes hold one known window each; the churn itself runs only at natural boundaries | #584 |
| A running secondary is excluded at syscall migration preparation and reallowed before commit, so it dispatches the syscall once on the same CPU | an isolated QEMU experiment used a bounded rendezvous to let the parent restore affinity with `sched_setaffinity` between preparation and commit. The ordinary affinity fixture narrows the mask once and observes a handback | #638 |
| A spread child reaches CPU 0 EL0 late under four-core load while its parent waits on CPU 1, then the real timer makes it leave with no CPU 0 successor | the shared fixture observes the actual timer leave; the missed-arrival negative deliberately keeps CPU 0 closed instead of producing a naturally delayed arrival | #705 |
| A fatal exception interrupts the initiating CPU while it retains VM, process-image or FD pool metadata ownership | the shared boot fixture holds each real pool guard deliberately while a full machine stop queries the diagnostic mint and verifies Busy; it does not cause an actual fault halfway through metadata updates | #637 |
| A completed freelist contention participant returns to its idle loop before the primary disarms the phase under uneven core scheduling | the 678 QEMU overlay delays primary disarm and requires the old secondary loop to fail; the ordinary boot uses the same phase-wide completion bound | #678 |
| A host deschedules a probe participant across the old wall-clock arrival deadline, or a participant keeps ticking without entering its armed probe | the peer-tick QEMU lane masks IRQs during a 750 ms delay before each probe entry; the refusal control suppresses entries while timer interrupts continue | #651 |
| A tick arrives between an earlier measurement and stop acknowledgement, then release is observed before another tick | the resume control forces a pre-stop tick and freezes the later observation at the actual release baseline; reverting the trusted ticket mint must falsely admit resume | #730 |
| A naturally stalled shell under sustained host load retains peer output, XOFF or an incomplete input line | the console GDB lane seeds these states before boot to prove decoding; the load loop reports observed load but does not guarantee a stall or its cause | #679 |
| Four-core process churn reaches a natural ASID wrap while a peer initiates the stop | the shortened QEMU finder jumps the unassigned counter forward at phase two; the seeded GDB lane checks decoding and refusal, not natural wrap timing | #643 |
| A real block device fails a request, stops completing a submitted transfer, or fails to acknowledge reset under sustained I/O | the DMA QEMU fixture substitutes device-side MMIO and completion responses while running the maintained driver; it cannot validate physical cache coherence or the real reset guarantee | #624 |
| An invariant stops during a naturally stale or corrupted process-frame transition under churn | the no-frame fixture calls the ordinary stop entry; exec-failure context controls alter the frame address or current generation in GDB at the real typed assembly entry | #706 |
| GEM stops completing TX, or its halt cannot confirm quiescence, under sustained real Ethernet traffic | the on-demand RPi5 GEM fixture hides actual USED/TGO observations while preserving the maintained ownership and halt bodies; it checks retained authority and refusal of later sends but does not create a naturally stalled MAC | #707 |
| A secondary faults during CPU_ON and the primary releases its start reservation between the failed crash-stop CAS and the holder load | the oops QEMU start-release mode freezes the peer before its holder load, finishes the primary reservation, then releases both CPUs; it does not rely on natural host scheduling | #556 |
| A long core-0 interrupt mask (DDB, a slow masked section) lands while a peer has deadline or NetRx sleepers due | the main lanes' /bin/peer-sleep masks core 0 for one bounded spin around one deadline sleeper; the uart-wake peer suite freezes CPU0 in GDB at its timer entry so it holds no lock, and checks that CPU1's own tick enters the wake | #829 |
| A per-tick GDB all-stop (breakpoints on every timer tick on all cores) over the DDB uart workload; one sample had ash's `wait $!` for two background `/bin/sleep` children hang | not reproduced in 6 perturbed runs (#871 issuecomment-6303298193); a code read found no lost-SIGCHLD window, so no lane holds it | #871 |
| Concurrent ext2 reads make an ordinary ext2 writer park, with the last count dropped by a normal reader or a rejected admission before ownership release | optional QEMU shell GDB observers cover same-continuation resume for mkdirat after both wake sources and for unlinkat, renameat, truncate, ftruncate and mutating openat after a normal reader leaves; the normal boot covers filesystem behavior without forcing this order | #1481 |
| A contended ext2 directory read receives a caught signal or SIGKILL before a concurrent writer releases admission | optional QEMU shell observations hold the writer and reader at existing boundaries; a caught signal keeps the directory blocked and preserves its delivered prefix and offset, and SIGKILL wakes the same kernel call without producing directory data | #1481 |
| TCP accept resumes a pending handshake while another core holds that connection mutex | the boot contention probe holds the same mutex across one accept attempt and requires Busy followed by reacquisition of the same slot and generation; an isolated QEMU replay also checks RX return through the full syscall | #1481 |
| An ext2 position holder is preempted on the same CPU as a waiter that must sleep before the holder can resume | an isolated QEMU and RPi5 probe pins both workers, extends one guarded seek and opens the holder's scoped EL1 test window; all four observed transitions and the shared offset agree | #1481 |
| A DDB stop arrives during ASID preparation while the CPU still publishes the outgoing process and holds an incoming reservation | the DDB UART lane samples switch, block and exit reservations at GDB breakpoints on the real preparation path, checks the exit claim clears, and bttest drives the stack claim renderer | #898, #1522 |
| A diagnostic read is interrupted by a same-CPU snapshot reader while another CPU retains independent reporting state | the existing concurrent oops lane uses GDB to plant the local and peer claims in turn, checks the actual Busy return and per-CPU staging, then restores the injected state before the ordinary report verdicts | #1487 |
