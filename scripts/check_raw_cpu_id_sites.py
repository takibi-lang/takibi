#!/usr/bin/env python3
"""Every raw cpu_id() call in the kernel is counted per file (#638).

Under KERNEL_PREEMPTIBLE == 0 a task does not leave its CPU while it runs at
EL1, so `let core = cpu_id(); ... a[core] = ...` names the CPU the write runs
on. Once the kernel is preemptible that stops being true: a task preempted
between the read and the use can resume on another CPU and write that CPU's
slot from the wrong one. The preempt_off region (`preempt_off (cpu) {...}`,
kernel/kernel/cpu_authority.tkb) is the form that stays correct, because it
holds the CPU for its whole body; a raw cpu_id() outside it is an implicit
dependency on the constant that no static_assert names.

This check is the flip's inventory of those sites. Each file's count is
frozen with a kind:

- MINT: the authority's own file;
- FLIP: not yet reviewed; the flip moves the site into a region, shows it
  runs with IRQs masked or in interrupt context (where no switch happens),
  or shows a wrong CPU is harmless (a diagnostic), and then relabels it;
- REVIEWED_SITES, keyed by file and function (#1474): read before the flip,
  and each call holds under preemption for the reason the entry gives (#638
  stage 9). A count change in that function, or a call in another function
  of the file, is refused.

A new call, a removed call, or a file whose count changed without its entry
is refused, so the inventory stays current. It does not prove a site
correct; it keeps the worklist from growing unseen.
"""

import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import code_only, kernel_tree

ROOT = Path(__file__).resolve().parent.parent
KERNEL = ROOT / "kernel"

MINT = "mint"
FLIP = "flip"

CALL = re.compile(r"\bcpu_id\s*\(\s*\)")

# file -> (count, kind, reason): the calls of a file outside REVIEWED_SITES.
LISTED = {
    "kernel/kernel/cpu_authority.tkb": (4, MINT, "normal region entry and availability, plus the approved exception-only unscoped constructor (#1159, #638)"),
}

# "file::function" -> (count, reason): calls read before the flip that hold
# under preemption for the reason given (#638 stage 9, #1474). Keyed by
# function, so a new call in an already reviewed file is refused rather
# than absorbed by the file's label.
REVIEWED_SITES = {
    "kernel/arch/amd64/boot/cpu.tkb::cpu_id": (1, "#2803: the definition of cpu_id for AMD64, which reads the CPU's GS base; its callers are the sites this check counts"),
    "kernel/fs/ext2/mutation_lock.tkb::ext2_mutation_guard_mint_cpu": (1, "#638: the blocking and try-acquire paths sample the CPU when minting the private guard after taking the mutex. The drain transition copies it; no indexing, admission decision, or unlock reads it. A resumed waiter may run on another CPU; both release paths name the same mutex"),
    "kernel/fs/ext2/mutation_lock.tkb::ext2_mutation_take_without_readers_unchecked": (1, "#638: only the two contention control paths call this after taking the mutex. The sample initializes the same unused guard field; neither control nor release uses it to select a CPU or authority"),
    "kernel/mm/page.tkb::page_reserve_cpu": (1, "#638: the sole caller samples and publishes the issuer under the IRQ-masking page-pool Mutex. The selected slot travels in the linear PageReservation for later debit and release across migration"),
    "kernel/kernel/process.tkb::scheduled_process_alloc_boot_thread": (1, "#638: its sole caller is execution reset, reached only from the primary test driver before boot handoff; reset closes scheduling before the sample and peers cannot dispatch yet. The bounded CPU value sets only the new boot record affinity mask; this is reviewed caller context, not a typed CPU lifetime"),
    "kernel/kernel/process.tkb::kernel_process_spread_timer_progress": (1, "#638: acquires the IRQ-masking ProcessRunGuard before its CPU1 fixture-role read; all uses of that predicate and guarded fixture updates finish before unlock; no post-unlock scheduling claim"),
    "kernel/kernel/process.tkb::kernel_process_spread_timer_enter": (1, "#638: acquires the IRQ-masking ProcessRunGuard before the CPU0 sample; the changing predicate and its immediate guarded update stay under that hold; timer-schedule caller is interrupt context, not a substitute for this local hold"),
    "kernel/kernel/process.tkb::kernel_process_spread_timer_left": (1, "#638: borrows ProcessRunGuard across the CPU0 check and immediate Left-phase bookkeeping; the caller passes the guard and unlocks only after return; no sampled CPU value or deferred action escapes"),
    "kernel/kernel/process.tkb::kernel_process_stack_interrupt_depart": (1, "#638: preempt_off holds this CPU while comparing and clearing the departing stack owner under the process-run guard"),
    "kernel/kernel/process.tkb::kernel_process_stack_idle_complete": (1, "#638: preempt_off holds this CPU while checking the outgoing stack owner, clearing it and recording the exit-stack release; the later reap uses process handles"),
    "kernel/kernel/process.tkb::kernel_process_stack_idle_yield": (1, "#638: preempt_off holds this CPU while checking the outgoing stack owner and publishing the unowned Ready stack under the process-run guard"),
    "kernel/kernel/process.tkb::kernel_process_stack_idle_blocked": (1, "#638: preempt_off holds this CPU while checking and clearing the outgoing stack owner; a later wake can select the now unowned stack"),
    "kernel/kernel/process.tkb::kernel_process_core0_leave_excluded": (1, "#638: the CPU0 predicate and its immediate current-slot and scheduler updates all run inside the same preempt_off region under the process-run guard"),
    "kernel/kernel/process.tkb::kernel_process_scheduler_probe_stack_depart": (1, "#638: the probe compares and clears the parked stack owner inside preempt_off and under the process-run guard; its return reports the completed check"),
    "kernel/kernel/process.tkb::kernel_process_current_cpu_allows": (1, "#638: the run guard protects the CPU and affinity snapshot; the sole reschedule wrapper is the boot probes' frame-less dispatch (kernel_syscall_dispatch_probe, test only, #2707), whose CPU-local request after unlocking is a probe's hint that no production path depends on"),
    "kernel/kernel/process.tkb::kernel_process_stack_owner_probe": (1, "#638: its local IRQ-masking run guard covers the CPU-role sample, the temporary synthetic stack owner and its restoration; only the probe verdict leaves the hold"),
    "kernel/kernel/ext2_deferred_reclaim_evidence.tkb::kernel_ext2_reclaim_drained_note": (1, "#1626: the test root records which CPU's idle pass drained a deferred batch, for one log line; nothing indexes or decides on it"),
    "kernel/kernel/process.tkb::kernel_process_el1_preempt_scenario": (3, "#638: the three reads observe the starting CPU, the first resume before the affinity change, and the second resume on the requested target. The saved observation is used for comparison, and the affinity update uses the separately validated target argument"),
    "kernel/kernel/process.tkb::kernel_process_secondary_start": (4, "#638: the sole caller runs on the architectural per-CPU idle stack. The first sample runs with ordinary IRQs enabled and only tests the active-core prefix; idle has no current task for the EL1 timer to switch, and non-timer IRQs return the interrupted frame. The first-start check and the pick take fresh samples under the IRQ-masking run guard. #2321: the fourth names this core's bits under the same guard"),
    "kernel/kernel/process.tkb::kernel_process_idle_wait_begin": (1, "#2321: called by the idle loop alone, on this CPU's idle stack with ordinary IRQs masked by its caller; there is no current task to move"),
    "kernel/kernel/process.tkb::process_wake_spreads": (1, "#2321: borrows the IRQ-masking ProcessRunGuard; the core is compared with the idle cores and with the woken process's mask before the hold ends"),
    "kernel/kernel/process.tkb::kernel_crash_trace_cpu": (1, "#638: the sole trace writer masks ordinary IRQs before sampling; the bounded sample selects its per-CPU cursor and record segment, and all cursor and record stores finish before the matching restore. This review covers CPU placement during that writer interval"),
    "kernel/kernel/process.tkb::kernel_process_idle_starvation_note": (1, "#638: borrows the IRQ-masking ProcessRunGuard through raw CPU eligibility walk, existing typed per-CPU count region and starvation diagnostic; its caller unlocks only after return; no new idle or scheduler guarantee"),
    "kernel/kernel/process.tkb::kernel_process_tick_wake_enqueue": (1, "#638: borrows the IRQ-masking ProcessRunGuard across current-CPU sampling and the immediate queue-link, queue-head and due-word updates; the retained core names this core's queues, not future task execution authority"),
    "kernel/kernel/process.tkb::kernel_process_tick_wake_one": (1, "#638: interrupt helper borrows ProcessRunGuard across the current-CPU tick-before load and immediate watched-core/first diagnostic updates; its scan caller passes the same guard; no post-unlock scheduling or whole wake-protocol claim"),
    "kernel/printk/log_ring_trace.tkb::log_ring_trace_store": (1, "#638: captured CPU selects AtomicWord event storage with a unique fetch_add slot, not execution authority; reader ordinals preserve logical order across buffer placement; current storm writers hold whole-line preempt_off or run from idle, preserving the existing per-writer stream premise; one-reader and closed-window premises remain caller-reviewed"),
    "kernel/kernel/protocol_trace.tkb::protocol_trace_record": (1, "#638 stage 9: event CPU metadata, not a CPU-array index; all observer and synthetic-open-probe callers hold the ProcessRunGuard, whose Mutex masks IRQs until after recording; this is current-caller evidence, not typed trace storage"),
    "kernel/kernel/profile_session.tkb::profile_session_sync": (1, "#638 stage 9: called only by timer_irq_handler, kernel_world_stop_serve and kernel_ddb_enter_stopped, interrupt/nmi contexts with ordinary IRQs excluded; the CPU read, core-state accesses and local PMU arm/disarm finish before exception return"),
    "kernel/kernel/profile_session.tkb::profile_session_irq": (1, "#638 stage 9: an interrupt function called by profile_sample_irq in the PMU handler; ordinary IRQs exclude migration throughout the CPU-indexed state/buffer accesses, and the nested buffer lock restores the already-masked state"),
    "kernel/kernel/profile_session.tkb::irqsoff_open": (1, "#638 stage 9: mutex_irq_save calls it after irq_save, and irq_mask_cost_daif calls it after msr_daifset_irq; the CPU-indexed walk and stores finish while the caller's IRQ mask is still held"),
    "kernel/kernel/profile_session.tkb::irqsoff_close": (1, "#638 stage 9: mutex_irq_restore calls it before enable_irq, and irq_mask_cost_daif before msr_daifclr_irq; the CPU-indexed close, walks and stores finish before either caller unmasks"),
    "kernel/kernel/syscall.tkb::kernel_syscall_dispatch_action": (1, "#638: only getcpu's non-null CPU output arm takes an instantaneous CPU sample after validating its user range; the sampled scalar is copied as the ABI result, with no per-CPU storage lookup or execution authority. A later move during copyout preserves the sampled observation"),
    "kernel/kernel/syscall.tkb::syscall_syslog_copy": (1, "#638: sampled CPU only gates the once-only AtomicWord peer-completion evidence line after a successful copy; it neither indexes CPU storage nor authorizes a user write, whose range is tied to ProcessCurrent and whose staging is owned by SyscallSlot; no whole-copy CPU-stability claim"),
    "kernel/kernel/syscall.tkb::syscall_system_stop_stopped": (1, "#638: initiator CPU is direct DDB output only on Complete machine stop; world_stop_debug_begin retains IRQ masking, disable_irq is explicit, keep_forever never restores flags or resumes peers; Busy/Partial return before the read"),
    "kernel/lib/occupancy.tkb::world_stop_hold": (1, "#638: interrupt function reached only from world_stop_interrupt_hold in the NMI stop service; ordinary IRQs exclude migration through owner comparison, acknowledgement, hold and retirement"),
    "kernel/lib/occupancy.tkb::world_stop_begin_config": (1, "#638: validation before the claim; all current subset-stop callers are world_stop_probe in boot secondary bringup or world_stop_peer_probe_secondary_run on the CPU-local idle stack, so the checked CPU cannot migrate; caller review, not a generic IRQ-masked API"),
    "kernel/lib/occupancy.tkb::world_stop_begin_claimed": (1, "#638: machine/debug callers retain mutex_irq_save through owner publication and stop; subset callers retain the reviewed boot/CPU-local idle context of world_stop_begin_config; the claim alone is not a migration guard"),
    "kernel/lib/occupancy.tkb::world_stop_machine_begin_kind": (1, "#638: mutex_irq_save precedes owner selection and world_stop_begin_claimed; refusal restores afterwards, success/partial retain saved flags until matching machine-stop release"),
    "kernel/lib/occupancy.tkb::cpu_start_reserve": (1, "#638: the CPU0 predicate precedes IRQ masking; sole caller kernel_secondary_boot_attempt runs from both platform main bringup paths before kernel_test_driver_run/handoff, not a migratable process; subsequent reservation holds saved IRQ flags; current-caller review"),
    "kernel/lib/occupancy.tkb::occupancy_cpu": (1, "#638: occupancy_enter has only occupancy_drain_secondary_run and schedule_contention_secondary_run callers, both inside the CPU-local idle loop; the visit leaves before dispatch/resume, so its captured slot stays on that CPU; no generic task-migration or nesting guarantee"),
    "kernel/kernel/stall_probe.tkb::stall_probe_note": (1, "#638: timer IRQ and CPU-local idle notes; CPU selects bounded AtomicWord diagnostic storage, with no execution authority or functional decision derived from the value; multiword notes remain best-effort stall evidence"),
    "kernel/kernel/stall_probe.tkb::stall_probe_refused": (1, "#638: sole caller kernel_process_next_ready records a process it may not take while retaining its IRQ-masking ProcessRunGuard; writes are AtomicWord diagnostic counters, not scheduler decisions"),
    "kernel/kernel/stall_probe.tkb::stall_probe_event": (1, "#638: sampled CPU is event metadata, not an array index; global fetch_add chooses the ring slot and all fields are AtomicWords; start/yield/block/wake callers record diagnostics only, with existing overwrite/torn-record limitations"),
    "kernel/arch/arm64/kernel/exception_evidence.tkb::kernel_ddb_enter_stopped": (1, "#1486: interrupt root with complete MachineStopped authority; records the inspecting CPU in the guarded DDB snapshot, not an unguarded CPU-array index"),
    "kernel/kernel/workload_evidence.tkb::workload_busy_record_progress": (1, "#638 stage 9: read while the process-run lock is held (an IRQ-masking Mutex guard) (the PinThen arm pins under the same guard)"),
    "kernel/kernel/workload_evidence.tkb::workload_busy_restart_step": (1, "#638 stage 9: the function borrows the ProcessRunGuard (an IRQ-masking Mutex guard), so no tick switches the task while it reads and uses the CPU"),
    "kernel/kernel/workload_evidence.tkb::workload_busy_start_profile": (1, "#638 stage 9: read while the process-run lock is held (an IRQ-masking Mutex guard) (start_guard, passed on to workload_profile_start)"),
    "kernel/kernel/workload_evidence.tkb::workload_clone_note": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_exec_commit_note": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_move_cost_progress": (1, "#638 stage 9: read inside the function's preempt_off region, so the tick count and the record name this CPU (#1316)"),
    "kernel/kernel/workload_evidence.tkb::workload_move_cost_report": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_ordinary_placement_note_syscall": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_console_progress": (2, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_core_read_ready": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_daemon_handoff": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_exec_report": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_mutation_note": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_net_wake_progress": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_read_peer_ready": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_read_progress": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_sleep_progress": (3, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_socket_served": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_socket_teardown": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_tty_progress": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_peer_wait_note": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_profile.tkb::workload_profile_capture_current_pid": (1, "#638 stage 9: every caller holds IRQs masked (its own irq_save, or the borrowed ProcessRunGuard), so no tick switches the task before the per-CPU profile slot is written (its one caller is workload_busy_record_progress_locked)"),
    "kernel/kernel/workload_profile.tkb::workload_profile_current_cpu": (1, "#638 stage 9: every caller holds IRQs masked (its own irq_save, or the borrowed ProcessRunGuard), so no tick switches the task before the per-CPU profile slot is written"),
    "kernel/kernel/workload_profile.tkb::workload_profile_interval_open": (1, "#638 stage 9: read while the process-run lock is held (an IRQ-masking Mutex guard) (the function borrows it; its caller is the busy probe's workload_profile_start)"),
    "kernel/kernel/workload_evidence.tkb::workload_settings_wake_ioctl_served": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_settings_wake_progress": (1, "#638 stage 9: test placement evidence: compares or records the CPU the syscall is on at that instant (a fact a later move does not undo), read only by the boot's workload report lines; no per-CPU state is indexed by it"),
    "kernel/kernel/workload_evidence.tkb::workload_busy_note_selected_locked": (5, "#638 stage 9: the function borrows the ProcessRunGuard (an IRQ-masking Mutex guard), so no tick switches the task while it reads and uses the CPU"),
    "kernel/kernel/workload_evidence.tkb::workload_busy_note_tick_locked": (1, "#638 stage 9: the function borrows the ProcessRunGuard (an IRQ-masking Mutex guard), so no tick switches the task while it reads and uses the CPU"),
    "kernel/kernel/workload_evidence.tkb::workload_busy_record_progress_locked": (8, "#638 stage 9: the function borrows the ProcessRunGuard (an IRQ-masking Mutex guard), so no tick switches the task while it reads and uses the CPU"),
    "kernel/kernel/workload_profile.tkb::workload_profile_irq_enter": (1, "#638 stage 9: called only from the IRQ dispatch and irq_finish, !{interrupt} roots entered with IRQs masked"),
    "kernel/kernel/workload_profile.tkb::workload_profile_irq_exit": (1, "#638 stage 9: called only from the IRQ dispatch and irq_finish, !{interrupt} roots entered with IRQs masked"),
    "kernel/kernel/workload_profile.tkb::workload_profile_transition_masked": (1, "#638 stage 9: read after its own irq_save and used before the restore, so no tick switches the task in between"),
    "kernel/kernel/process.tkb::kernel_process_affinity_set": (1, "#638 stage 9: read while the process-run lock is held (an IRQ-masking Mutex guard), so no tick switches the task before the answer is used under that lock; the new mask is stored in the same hold, so a move after it can only resume the task on a CPU the new mask allows, where leaving again is a harmless reschedule"),
    "kernel/kernel/process.tkb::kernel_process_block_current": (1, "#638 stage 9: read while the process-run lock is held (an IRQ-masking Mutex guard), so no tick switches the task before the answer is used under that lock, inside the block tail's PreemptOff span (#1323)"),
    "kernel/kernel/process.tkb::kernel_process_clone_unselectable_locked": (1, "#638 stage 9: read while the process-run lock is held (an IRQ-masking Mutex guard), so no tick switches the task before the answer is used under that lock"),
    "kernel/kernel/process.tkb::kernel_process_schedule": (1, "#638 stage 9: read while the process-run lock is held (an IRQ-masking Mutex guard), so no tick switches the task before the answer is used under that lock, inside the switch tail's PreemptOff span (#1323)"),
    "kernel/kernel/process.tkb::kernel_process_tick_leave_excluded": (1, "#638 stage 9: an !{interrupt} root, read under the run lock in the tick"),
    "kernel/kernel/process.tkb::kernel_process_tick_wake_if_due": (1, "#638 stage 9: an !{interrupt} root (the timer tick), entered with IRQs masked"),
    "kernel/kernel/process.tkb::scheduled_process_record_locked": (2, "#638 stage 9: read while the process-run lock is held (an IRQ-masking Mutex guard), so no tick switches the task before the answer is used under that lock (the function borrows the ProcessRunGuard; the CPU is a diagnostic word)"),
    "kernel/kernel/idle.tkb::kernel_idle_loop": (1, "#638 stage 9: kernel_tick_note runs from timer_irq_handler (interrupt context); kernel_secondary_main reads it during the secondary's PSCI bring-up, before it runs any task; kernel_idle_loop reads it on the idle stack, which has no current task, so the IRQ-return consult never switches it"),
    "kernel/arch/arm64/kernel/secondary.tkb::kernel_secondary_main": (1, "#638 stage 9: kernel_tick_note runs from timer_irq_handler (interrupt context); kernel_secondary_main reads it during the secondary's PSCI bring-up, before it runs any task; kernel_idle_loop reads it on the idle stack, which has no current task, so the IRQ-return consult never switches it"),
    "kernel/kernel/tick.tkb::kernel_tick_note": (1, "#638 stage 9: kernel_tick_note runs from timer_irq_handler (interrupt context); kernel_secondary_main reads it during the secondary's PSCI bring-up, before it runs any task; kernel_idle_loop reads it on the idle stack, which has no current task, so the IRQ-return consult never switches it"),
    "kernel/drivers/block/memory.tkb::block_slot_acquire": (1, "#638 stage 9: block_slot_acquire uses it only as the first slot to try; the slot is won by a compare-exchange, so a move makes the preference another CPU's and nothing else"),
    "kernel/kernel/console_contention_evidence.tkb::console_ddb_note_entry": (1, "#638 stage 9: console_ddb_note_entry runs from kernel_ddb_enter, an !{interrupt} root entered with IRQs masked, before the IRQ-return consult"),
    "kernel/kernel/irq_counts.tkb::irq_count_record": (1, "#638 stage 9: read in interrupt context (an !{interrupt} root, entered with IRQs masked), where the IRQ-return consult has not run yet, so no switch falls before the read's use: irq_count_record, called from the GIC dispatch"),
    "kernel/kernel/log_storm_evidence.tkb::log_storm_secondary_run": (1, "#638 stage 9: log_storm_secondary_run runs only from kernel_idle_loop on a secondary, which has no current task, so the IRQ-return consult never switches it and the CPU it reads stays its own"),
    "kernel/kernel/nic_irq_affinity.tkb::nic_irq_handled": (1, "#638 stage 9: read in interrupt context (an !{interrupt} root, entered with IRQs masked), where the IRQ-return consult has not run yet: nic_irq_handled, called by the platform dispatch before the EOI, counts the taking core"),
    "kernel/kernel/pool_lock_wait.tkb::pool_lock_wait_contended": (1, "#638 stage 9: picks the row a contended acquire is counted in; the add is atomic, so a move after the read only counts in another CPU's row (#1159), a diagnostic"),
    "kernel/kernel/profile_samples.tkb::profile_sample_irq": (1, "#638 #1159: the sampled PMU IRQ uses this one narrowed CPU observation for the confined CpuHere mint before same-frame return; nested debug stops resume the same interrupt"),
    "kernel/kernel/uart_irq_affinity.tkb::uart_irq_hang_arm": (1, "#638 stage 9: read in interrupt context (an !{interrupt} root, entered with IRQs masked), where the IRQ-return consult has not run yet: uart_irq_serve and uart_irq_hang_poll; and #980 uart_irq_hang_arm compares the target with the caller only to refuse a self-hang, and its EL0 caller (/lib/hang-core) is pinned to one CPU, so a move resumes it on that same CPU"),
    "kernel/kernel/uart_irq_affinity.tkb::uart_irq_hang_poll": (1, "#638 stage 9: read in interrupt context (an !{interrupt} root, entered with IRQs masked), where the IRQ-return consult has not run yet: uart_irq_serve and uart_irq_hang_poll; and #980 uart_irq_hang_arm compares the target with the caller only to refuse a self-hang, and its EL0 caller (/lib/hang-core) is pinned to one CPU, so a move resumes it on that same CPU"),
    "kernel/kernel/uart_irq_affinity.tkb::uart_irq_serve": (1, "#638 stage 9: read in interrupt context (an !{interrupt} root, entered with IRQs masked), where the IRQ-return consult has not run yet: uart_irq_serve and uart_irq_hang_poll; and #980 uart_irq_hang_arm compares the target with the caller only to refuse a self-hang, and its EL0 caller (/lib/hang-core) is pinned to one CPU, so a move resumes it on that same CPU"),
    "kernel/lib/diagnostic_ring.tkb::diagnostic_trace_record": (1, "#638 stage 9: read in interrupt context (an !{interrupt} root, entered with IRQs masked), where the IRQ-return consult has not run yet, so no switch falls before the read's use: diagnostic_trace_record is !{interrupt}, so every caller holds IRQs masked (#641 D1)"),
    "kernel/lib/peer_tick_window.tkb::peer_tick_window_peer": (1, "#638 stage 9: peer_tick_window_peer's callers are the contention probes, run either by the boot thread from kernel_secondary_boot_report (its affinity mask names only core 0, #831, so a switch resumes it on core 0) or by a secondary's kernel_idle_loop (no current task, never switched)"),
    "kernel/platform/qemu/boot.tkb::cpu_id": (1, "#638 stage 9: the definition of cpu_id() itself (the pattern matches its declaration), not a call"),
    "kernel/platform/rpi5/boot.tkb::cpu_id": (1, "#638 stage 9: the definition of cpu_id() itself (the pattern matches its declaration), not a call"),
    "kernel/arch/riscv/kernel/kernel_trap.tkb::riscv_trap_interrupt_serve": (1, "#1844: under the interrupt root riscv_trap_interrupt with sstatus.SIE clear since the trap, so nothing switches before the reason word of this hart is taken"),
    "kernel/platform/soc_i9/intc.tkb::platform_irq_dispatch": (1, "#1844: under the interrupt root riscv_trap_interrupt, before irq_nest_open, with sstatus.SIE clear since the trap; it only checks that this is hart 0"),
    "kernel/arch/riscv/boot/cpu.tkb::cpu_id": (1, "#1841 slice 2: the definition of the riscv32 cpu_id() itself (read_tp), not a call"),
    "kernel/platform/rpi5/intc.tkb::gic_pmu_core_enable": (1, "#638 stage 9: gic_pmu_core_enable runs only in each core's bring-up (platform_irq_init on core 0, kernel_secondary_main on a peer), before that core runs any task"),
    "kernel/platform/rpi5/xhci_irq_affinity.tkb::xhci_irq_handled": (1, "#638 stage 9: read in interrupt context (an !{interrupt} root, entered with IRQs masked), where the IRQ-return consult has not run yet: xhci_irq_handled, called by the RPi5 dispatch before the EOI, counts the taking core"),
    "kernel/printk/console_lock.tkb::console_measure_note_acquire": (1, "#638 stage 9: console_measure_note_acquire reads it under a borrowed ConsoleGuard, an IRQ-masking Mutex guard, so no tick switches the holder before the CPU bit is recorded"),
    "kernel/printk/log.tkb::kernel_console_owner_word": (1, "#638 stage 9: kernel_log_core_here selects the emergency polling bit including the terminal fallback; the reserve's CPU tag travels in its token; the console owner word is taken only on masked terminal or stopped-world paths; the peer probe runs in a secondary's idle loop (see the review comment in the file)"),
    "kernel/printk/log.tkb::kernel_log_core_here": (1, "#638 stage 9: kernel_log_core_here selects the emergency polling bit including the terminal fallback; the reserve's CPU tag travels in its token; the console owner word is taken only on masked terminal or stopped-world paths; the peer probe runs in a secondary's idle loop (see the review comment in the file)"),
    "kernel/printk/log.tkb::kernel_log_peer_probe_step": (1, "#638 stage 9: kernel_log_core_here selects the emergency polling bit including the terminal fallback; the reserve's CPU tag travels in its token; the console owner word is taken only on masked terminal or stopped-world paths; the peer probe runs in a secondary's idle loop (see the review comment in the file)"),
    "kernel/printk/log.tkb::kernel_log_reserve": (1, "#638 stage 9: kernel_log_core_here selects the emergency polling bit including the terminal fallback; the reserve's CPU tag travels in its token; the console owner word is taken only on masked terminal or stopped-world paths; the peer probe runs in a secondary's idle loop (see the review comment in the file)"),
    "kernel/platform/rpi5/fan.tkb::rpi5_fan_tick": (1, "#2322: called only from the RPi5 timer interrupt, where no switch happens; the sample is compared with 0 and never indexes, and the fan's record is under its own lock"),
}

FN = re.compile(r"\bfn\s+(\w+)")


def per_function(text):
    """Raw calls of one file by the function whose `fn` precedes them."""
    code = code_only(text)
    starts = [(match.start(), match.group(1)) for match in FN.finditer(code)]
    found = {}
    for call in CALL.finditer(code):
        name = None
        for position, candidate in starts:
            if position > call.start():
                break
            name = candidate
        found[name] = found.get(name, 0) + 1
    return found


def counts_of(texts):
    found = {}
    for relative, text in texts.items():
        n = len(CALL.findall(code_only(text)))
        if n:
            found[relative] = n
    return found


def problems_of(texts, listed, reviewed=None):
    reviewed = reviewed or {}
    problems = []
    remainder = {}
    seen_sites = set()
    for relative, text in sorted(texts.items()):
        for function, n in sorted(per_function(code_only(text)).items(), key=lambda kv: str(kv[0])):
            site = f"{relative}::{function}"
            if site in reviewed:
                seen_sites.add(site)
                if reviewed[site][0] != n:
                    problems.append(
                        f"{site}: {n} raw cpu_id() call(s), reviewed as "
                        f"{reviewed[site][0]}: review the change and update the "
                        "entry (#638, #1474)")
            else:
                remainder[relative] = remainder.get(relative, 0) + n
    for relative, n in sorted(remainder.items()):
        if relative not in listed:
            problems.append(
                f"{relative}: {n} raw cpu_id() call(s) and no entry: use a "
                "preempt_off region, or list the file with its reason (#638)")
        elif listed[relative][0] != n:
            problems.append(
                f"{relative}: {n} raw cpu_id() call(s), listed as "
                f"{listed[relative][0]}: review the change and update the "
                "entry (#638)")
    for relative in sorted(listed):
        if relative not in remainder:
            problems.append(f"{relative}: listed but has no unreviewed raw "
                            "cpu_id() call; remove its stale entry")
    for site in sorted(reviewed):
        if site not in seen_sites:
            problems.append(f"{site}: reviewed but has no raw cpu_id() call; "
                            "remove its stale entry")
    return problems


def controls():
    """The check must refuse the shapes it exists to catch."""
    one = {"k/a.tkb": "fn f() -> usize { return cpu_id(); }\n"}
    good = {"k/a.tkb": (1, FLIP, "x")}
    if problems_of(one, good):
        sys.exit("ERROR raw-cpu-id-sites: control: a listed site was refused")
    cases = {
        "unlisted call": (one, {}),
        "count grew": ({"k/a.tkb": one["k/a.tkb"] + "fn g() { let c = cpu_id ( ); }\n"}, good),
        "stale entry": ({}, good),
    }
    for label, (texts, listed) in cases.items():
        if not problems_of(texts, listed):
            sys.exit(f"ERROR raw-cpu-id-sites: control '{label}' was not refused")
    if problems_of({"k/b.tkb": "// cpu_id()\n/* cpu_id() */\n"}, {}):
        sys.exit("ERROR raw-cpu-id-sites: control: a comment was refused")
    # #1474: a reviewed function is matched by name and count; a new call in
    # another function of the same file is not absorbed by the review.
    two = {"k/a.tkb": one["k/a.tkb"] + "fn g() -> usize { return cpu_id(); }\n"}
    seen = {"k/a.tkb::f": (1, "x")}
    if problems_of(one, {}, seen):
        sys.exit("ERROR raw-cpu-id-sites: control: a reviewed site was refused")
    reviewed_cases = {
        "new function in a reviewed file": (two, {}, seen),
        "reviewed function grew": ({"k/a.tkb": "fn f() -> usize { let a = cpu_id(); return cpu_id(); }\n"}, {}, seen),
        "stale reviewed site": ({}, {}, seen),
    }
    for label, (texts, listed, reviewed) in reviewed_cases.items():
        if not problems_of(texts, listed, reviewed):
            sys.exit(f"ERROR raw-cpu-id-sites: control '{label}' was not refused")
    return len(cases) + 3 + len(reviewed_cases)


# GitHub issue #1626: the flip's second inventory. Every naming of
# KERNEL_PREEMPTIBLE in a kernel .tkb or a kernel/models .tla file is
# counted per file, split into code (the definition and static_asserts) and
# comment notes, against a kind and a reason:
#
# - DEFINE: the constant itself (kernel/lib/execution_model.tkb);
# - ASSERT: a static_assert the flip must retire, by moving its site into a
#   preempt_off region, an IRQ-masked hold, or a written argument;
# - PREMISE: a comment or model assumption that holds only while the
#   constant is 0; the flip must revisit it;
# - INDEPENDENT: a comment saying the site no longer (or never did) rest on
#   the constant, usually where an assert was retired.
#
# A new, removed or recounted naming, or a file with no entry, is refused.
# Like the cpu_id() inventory, it cannot find a site that depends on the
# constant without naming it; it keeps the named worklist from drifting.
DEFINE = "define"
ASSERT = "assert"
PREMISE = "premise"
INDEPENDENT = "independent"
PREEMPTIBLE = re.compile(r"\bKERNEL_PREEMPTIBLE\b")
PREEMPTIBLE_ASSERT = re.compile(r"\bstatic_assert\s*\(\s*KERNEL_PREEMPTIBLE\b")

# file -> (code namings, comment namings, kind, reason)
PREEMPTIBLE_SITES = {
    "kernel/lib/execution_model.tkb": (2, 0, DEFINE, "the constant and its own static_assert; the flip sets it to 1 (#1626 S7)"),
    "kernel/fs/ext2/mutation_lock.tkb": (1, 1, ASSERT, "a mutator waiting on its own CPU's reader cannot happen while a reader runs to completion"),
    "kernel/arch/amd64/boot/firmware.tkb": (1, 0, ASSERT, "the buffer that the firmware writes has no lock: the AMD64 boot path runs on one CPU, before any task exists"),
    "kernel/arch/amd64/kernel/timer.tkb": (1, 0, ASSERT, "the AMD64 tick handler only counts and returns to what it interrupted: no task is switched on it"),
    "kernel/arch/amd64/kernel/event_wait.tkb": (1, 0, ASSERT, "one event word, consumed by whoever waits on the CPU: a task switched in between a waiter's look at its predicate and its wait could take another's event; the flip decides with the riscv32 and arm64 waits"),
    "kernel/kernel/el1_preempt_scenario.tkb": (1, 2, ASSERT, "the stage 8 EL1 window is the one place a tick at EL1 switches; elsewhere a handler runs to completion"),
    "kernel/kernel/tick.tkb": (0, 1, PREMISE, "the IRQ-return consult only requests a reschedule at EL1; this is the line the flip changes"),
    "kernel/kernel/cpu_authority.tkb": (0, 1, PREMISE, "the EL1 IRQ return consults the preempt count only inside the stage 8 window"),
    "kernel/fs/ext2/ext2.tkb": (0, 1, PREMISE, "the per-core pool bound assumes one live user per CPU"),
    "kernel/drivers/block/block_slot.tkb": (0, 1, PREMISE, "the slot hint keeps a CPU's operations on one slot"),
    "kernel/drivers/block/memory.tkb": (0, 3, PREMISE, "slot number equals core number and a CPU keeps its cache slot; one retired assert is noted beside them"),
    "kernel/kernel/syscall.tkb": (0, 1, PREMISE, "at most one scratch section per CPU is live, so the acquire never waits (stale since #1586 lets a handler sleep; revisit at the flip)"),
    "kernel/kernel/task_mutex_wait.tkb": (0, 1, PREMISE, "a sleeping waiter's holder is off every CPU only because holders are not preempted"),
    "kernel/kernel/workload_evidence.tkb": (0, 1, PREMISE, "the measured wait bound counts a competitor switched out at its syscall return"),
    "kernel/models/Wait4Block.tla": (0, 1, PREMISE, "the model assumes no preemption inside the wait4 block path"),
    "kernel/models/StackOwnership.tla": (0, 1, PREMISE, "trace events are produced outside the stage 8 window"),
    "kernel/kernel/test_driver_phase.tkb": (0, 1, INDEPENDENT, "the test-driver phase token replaced the assert stand-in (#1462)"),
    "kernel/mm/page.tkb": (0, 2, INDEPENDENT, "the assert was retired: the IRQ-masking pool Mutex covers the hold"),
    "kernel/mm/process_image.tkb": (0, 1, INDEPENDENT, "the assert was retired after review"),
    "kernel/lib/boot_once.tkb": (0, 1, INDEPENDENT, "the boot phase, not the constant, bounds the once"),
    "kernel/lib/slot_pool_wait.tkb": (0, 1, INDEPENDENT, "since #1586 holders may outnumber cores even at 0"),
    "kernel/kernel/fd_table.tkb": (0, 1, INDEPENDENT, "the ownership argument does not depend on the constant"),
    "kernel/kernel/process.tkb": (0, 2, INDEPENDENT, "the assert was retired by the #638 stage 9 review"),
    "kernel/printk/log.tkb": (0, 2, INDEPENDENT, "the storm line runs in one preempt_off region; the assert was retired"),
    "kernel/drivers/serial/terminal.tkb": (0, 1, INDEPENDENT, "the IRQ mask, not the constant, keeps the holder on its CPU"),
    "kernel/drivers/serial/terminal_echo.tkb": (0, 1, INDEPENDENT, "the IRQ-return consult refuses a masked shadow"),
    "kernel/drivers/serial/terminal_echo_ring.tkb": (0, 1, INDEPENDENT, "the guard masks IRQs, so the holder cannot be preempted"),
    "kernel/drivers/serial/terminal_state.tkb": (0, 1, INDEPENDENT, "the IRQ mask, not the constant, keeps the holder on its CPU"),
}


def preemptible_counts(relative, text):
    """(code namings, comment namings, static_asserts) of one file."""
    total = len(PREEMPTIBLE.findall(text))
    if not relative.endswith(".tkb"):
        return 0, total, 0
    code = code_only(text)
    n = len(PREEMPTIBLE.findall(code))
    return n, total - n, len(PREEMPTIBLE_ASSERT.findall(code))


def preemptible_problems(texts, sites):
    problems = []
    seen = set()
    for relative, text in sorted(texts.items()):
        code, notes, asserts = preemptible_counts(relative, text)
        if not code and not notes:
            continue
        seen.add(relative)
        entry = sites.get(relative)
        if entry is None:
            problems.append(
                f"{relative}: names KERNEL_PREEMPTIBLE ({code} in code, "
                f"{notes} in comments) and has no entry: list it with its "
                "kind and reason (#1626)")
            continue
        if (code, notes) != entry[:2]:
            problems.append(
                f"{relative}: names KERNEL_PREEMPTIBLE {code} time(s) in code "
                f"and {notes} in comments, listed as {entry[0]} and "
                f"{entry[1]}: review the change and update the entry (#1626)")
        if asserts and entry[2] not in (ASSERT, DEFINE):
            problems.append(
                f"{relative}: has a static_assert of KERNEL_PREEMPTIBLE but "
                f"is listed as {entry[2]} (#1626)")
        if entry[2] == ASSERT and not asserts:
            problems.append(
                f"{relative}: listed as an assert site but has no "
                "static_assert of KERNEL_PREEMPTIBLE (#1626)")
    for relative in sorted(sites):
        if relative not in seen:
            problems.append(f"{relative}: listed but no longer names "
                            "KERNEL_PREEMPTIBLE; remove its stale entry")
    for relative, entry in sites.items():
        if (len(entry) != 4 or entry[2] not in (DEFINE, ASSERT, PREMISE, INDEPENDENT)
                or not entry[3].strip()):
            problems.append(f"{relative}: entry {entry!r} is malformed")
    return problems


def preemptible_controls():
    """The inventory must refuse the shapes it exists to catch."""
    good_text = "fn f() { static_assert(KERNEL_PREEMPTIBLE == 0, \"x\"); }\n// KERNEL_PREEMPTIBLE\n"
    good = {"k/a.tkb": (1, 1, ASSERT, "x")}
    if preemptible_problems({"k/a.tkb": good_text}, good):
        sys.exit("ERROR raw-cpu-id-sites: control: a listed assert site was refused")
    cases = {
        "unlisted assert": ({"k/a.tkb": good_text}, {}),
        "new assert in a listed file": ({"k/a.tkb": good_text + "fn g() { static_assert(KERNEL_PREEMPTIBLE == 0, \"y\"); }\n"}, good),
        "new premise comment": ({"k/a.tkb": good_text + "// while KERNEL_PREEMPTIBLE is 0\n"}, good),
        "stale entry": ({}, good),
        "assert under a premise label": ({"k/a.tkb": good_text}, {"k/a.tkb": (1, 1, PREMISE, "x")}),
        "unlisted model assumption": ({"k/m.tla": "\\* KERNEL_PREEMPTIBLE = 0\n"}, {}),
    }
    for label, (texts, sites) in cases.items():
        if not preemptible_problems(texts, sites):
            sys.exit(f"ERROR raw-cpu-id-sites: control '{label}' was not refused")
    return len(cases) + 1


def main():
    count = controls()
    preemptible_count = preemptible_controls()
    texts = {}
    for path in kernel_tree(KERNEL.parent, "*.tkb"):
        texts[str(path.relative_to(ROOT))] = path.read_text()
    problems = problems_of(texts, LISTED, REVIEWED_SITES)
    named = dict(texts)
    for path in kernel_tree(KERNEL.parent, "*.tla"):
        named[str(path.relative_to(ROOT))] = path.read_text()
    problems += preemptible_problems(named, PREEMPTIBLE_SITES)
    for relative, (n, kind, reason) in LISTED.items():
        if kind not in (MINT, FLIP) or not reason.strip() or n < 1:
            problems.append(f"{relative}: entry ({n}, {kind!r}, {reason!r}) is malformed")
    for site, (n, reason) in REVIEWED_SITES.items():
        if "::" not in site or not reason.strip() or n < 1:
            problems.append(f"{site}: reviewed entry ({n}, {reason!r}) is malformed")
    if problems:
        for problem in problems:
            print(f"ERROR raw-cpu-id-sites: {problem}")
        sys.exit(1)
    flip = sum(n for n, kind, _ in LISTED.values() if kind == FLIP)

    def kinds(kind):
        return sum(1 for entry in PREEMPTIBLE_SITES.values() if entry[2] == kind)
    reviewed = sum(n for n, _ in REVIEWED_SITES.values())
    report_pass("raw-cpu-id-sites",
                f"{sum(n for n, _, _ in LISTED.values()) + reviewed} raw cpu_id() "
                f"calls, {flip} on the #638 flip worklist, {reviewed} reviewed in "
                f"{len(REVIEWED_SITES)} functions; KERNEL_PREEMPTIBLE named in "
                f"{len(PREEMPTIBLE_SITES)} files: {kinds(ASSERT)} assert sites, "
                f"{kinds(PREMISE)} premises, {kinds(INDEPENDENT)} independent "
                f"(#1626); {count + preemptible_count} controls",
                files=len(texts))


if __name__ == "__main__":
    main()
