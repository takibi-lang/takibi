#!/usr/bin/env python3
"""Build a source overlay that widens one named race window (GitHub #615).

The multicore route's decisive defects are windows between two critical
sections, and QEMU crosses them by chance: #609's shared-stack window showed
in about one run in five, and with its fix reverted it reproduced once in
ten. This overlay makes one window wide enough to be crossed on every run,
so a check whose removal the window exposes can be made to fail every time.

usage: build_qemu_race_window.py KERNEL_ROOT OVERLAY_ROOT WINDOW [--revert]

WINDOW names an entry in WINDOWS. The overlay inserts a spin at the window's
opening. With --revert it also removes the check the window is there to
exercise, which is the negative control. The ordinary source never contains
the spin, so no release or debug build can: the overlay is the only place it
exists, and scripts/check_race_window_overlay_only.py refuses it in kernel/.
"""

import os
from pathlib import Path
import shutil
import sys

from layout_text import AnchorCountError, layout_replace_once
from patch_reverted_control import CONTROLS


FIXED_REASON = "an injected race window runs on a named core"

# How the two writers of the profile session's race start it, and how the lone
# writer before the stop race does; window 1339 tells them apart by the sample
# count. Here and not in scripts/profile_kernel_session.py, which starts QEMU:
# an import of it would give every race lane that session's ports
# (scripts/check_qemu_lane_ports.py).
TWO_WRITER_START = "start 1000000 65536 16"
TWO_STOPPER_START = "start 1000000 1024 16"


def spin(label: str, peer_only: bool) -> str:
    # About 31 ms (the counter frequency over 32). A window that opens on a
    # peer spins on a peer only, so core 0's boot fixtures are not slowed.
    guard = "cpu_id() != 0" if peer_only else "true"
    expect = (f"    #[expect(fixed_core, reason = \"{FIXED_REASON}\")]\n"
              if peer_only else "")
    return (
        f"    // race window {label} (scripts/build_qemu_race_window.py)\n"
        + expect +
        f"    if ({guard}) {{\n"
        "        let race_window_start: u64 = counter_read();\n"
        "        #[expect(wall_clock_hold, reason = \"an injected race window holds this core for wall time\")]\n"
        "        while (counter_read() - race_window_start <\n"
        "               (counter_frequency() >> 5)) {}\n"
        "    }\n"
    )


# A window whose two sides wait for each other's step and not for a time
# (GitHub issues #2502, #2512) writes HELD where the sides have met; the build
# puts the window's own record there, and the boot reports whether it was
# reached. The limit only ends a boot whose window was missed.
HELD = "// race window held"
MEET_LIMIT_SECONDS = 20
RACE_678_REFUSED = (
    "    // race window 678 (scripts/build_qemu_race_window.py)\n"
    "    let race_678_phase: usize =\n"
    "        atomic_word_load(&freelist_probe_locked_phase) + 1;\n"
    "    if (atomic_word_load(&freelist_probe_armed) == 1 &&\n"
    "        peer_tally_count(&freelist_probe_tally, cpu) >= FREELIST_CONTENTION_ROUNDS) {\n"
    "        atomic_word_store(&race_678_refused[cpu], race_678_phase);\n"
    "    }\n")
RACE_609_ENTRY = ("kernel/process.tkb",
                  "fn kernel_process_stack_idle_blocked() {\n"
                  "    preempt_off (execution_cpu) {\n"
                  "        let core: usize = cpu_id();\n")
RACE_678_ARMED = ("fn freelist_contention_is_armed(cpu: {0..<KERNEL_MAX_CORES as usize})"
                  " -> bool {\n")
RACE_678_DONE = (
    "    // With per-round rendezvous this is the slowest peer's completion count\n"
    "    // at the instant the primary finishes, not a scheduler-granularity\n"
    "    // metric.\n")


# name -> the spin (file, the text it follows, peer only) and the check
# (file, its text, what --revert leaves in its place). A window whose defect
# the fix removed by construction lists several edits: --revert then puts back
# the write that made the defect possible as well as removing the check.
WINDOWS = {
    # A completed peer can re-enter before the primary disarms the phase.
    # Holding the primary here exposes the old restart-from-zero loop.
    # GitHub issue #860: per-peer arming keeps a completed peer out of the
    # probe by construction, so --revert also puts back the arming that
    # admitted it.
    # The primary waits until every peer that finished its rounds has asked
    # for the phase again: refused, or, in the reverted kernel, one round past
    # the last (GitHub issue #2512). The control needs every peer: the probe
    # judges the least of their counts.
    "678": {
        "spin": None,
        "words": "let mut race_678_refused: [AtomicWord; KERNEL_MAX_CORES];\n",
        "prepare": [
            ("kernel/freelist_contention_evidence.tkb", RACE_678_ARMED,
             RACE_678_ARMED + RACE_678_REFUSED),
            ("kernel/freelist_contention_evidence.tkb", RACE_678_DONE,
             RACE_678_DONE +
             "    // race window 678 (scripts/build_qemu_race_window.py)\n"
             "    let race_678_phase: usize =\n"
             "        atomic_word_load(&freelist_probe_locked_phase) + 1;\n"
             "    let race_678_start: u64 = counter_read();\n"
             "    let mut race_678_waiting: usize = 1;\n"
             "    #[expect(wall_clock_hold, reason = \"an injected race window holds this core until its peers have asked again\")]\n"
             "    while (race_678_waiting != 0 &&\n"
             f"           counter_read() - race_678_start < counter_frequency() * {MEET_LIMIT_SECONDS}) {{\n"
             "        race_678_waiting = 0;\n"
             "        for race_678_peer: usize in 1..<KERNEL_MAX_CORES {\n"
             "            if (race_678_peer < peer_tally_online(&freelist_probe_tally) &&\n"
             "                atomic_word_load(&race_678_refused[race_678_peer]) != race_678_phase &&\n"
             "                peer_tally_count(&freelist_probe_tally, race_678_peer) <=\n"
             "                    FREELIST_CONTENTION_ROUNDS) {\n"
             "                race_678_waiting = race_678_waiting + 1;\n"
             "            }\n"
             "        }\n"
             "    }\n"
             "    if (race_678_waiting == 0) {\n"
             f"        {HELD}\n"
             "    }\n"),
        ],
        "check": [("kernel/freelist_contention_evidence.tkb",
                   "    return atomic_word_load(&freelist_probe_armed) == 1 &&\n"
                   "           peer_tally_count(&freelist_probe_tally, cpu) < FREELIST_CONTENTION_ROUNDS;\n",
                   "    return atomic_word_load(&freelist_probe_armed) == 1;\n"),
                  # This kernel refuses nobody, so only the extra round counts.
                  ("kernel/freelist_contention_evidence.tkb", RACE_678_REFUSED, ""),
                  ("kernel/freelist_contention_evidence.tkb",
                  '    // The idle loop may enter again before the primary disarms this phase.\n'
                  "    // Keep the round in the phase's published count, not a fresh local loop:\n"
                  '    // an old rendezvous sequence must never authorize another allocation.\n'
                  '    while (peer_tally_count(&freelist_probe_tally, cpu) <\n'
                  '               FREELIST_CONTENTION_ROUNDS &&\n'
                  '           atomic_word_load(&freelist_probe_armed) == 1) {\n'
                  '        let sequence: usize = peer_tally_count(&freelist_probe_tally, cpu) + 1;\n'
                  '        if (freelist_probe_cycle(cpu, sequence)) {\n'
                  '            peer_tally_add(&freelist_probe_tally, cpu);\n'
                  '        }\n'
                  '    }\n',
                  '    for round: usize in 0..<FREELIST_CONTENTION_ROUNDS {\n'
                  '        if (atomic_word_load(&freelist_probe_armed) == 1) {\n'
                  '            if (freelist_probe_cycle(cpu, round + 1)) {\n'
                  '                peer_tally_add(&freelist_probe_tally, cpu);\n'
                  '            }\n'
                  '        }\n'
                  '    }\n')],
    },
    # Report the requested length after copying the actual short segment.
    # The compiler rejects an overread independently of this count control.
    "761-unbounded": {
        "spin": None,
        "check": [("kernel/syscall.tkb",
                   "    workload_peer_socket_served(false);\n"
                   "    return SyscallIoResult::Transferred(count);\n",
                   "    workload_peer_socket_served(false);\n"
                   "    return SyscallIoResult::Transferred(requested);\n")],
    },
    # Deliberately never open CPU 0. The finite child may finish on CPU 1,
    # but its parent must refuse wait4 without a timer leave observation.
    "705-missed-arrival": {
        "spin": None,
        "check": [("kernel/process.tkb",
                   "        match scheduled_process_set_affinity_mask(guard, slot, 1) {\n",
                   "        match scheduled_process_set_affinity_mask(guard, slot, 2) {\n")],
    },
    # The actual timer no-successor leave must be necessary to spread's
    # observation. Ordinary syscall migration after its finite spin cannot
    # satisfy this control; it must finish with the missing-ToIdle diagnosis.
    "705": {
        "spin": None,
        "check": [("kernel/process.tkb",
                   "    if (kernel_process_tick_leave_excluded(current, proof)) {\n",
                   "    if (false) {\n")],
    },
    # GitHub issue #609: a peer published its process Blocked in wait4 and
    # still stands on that process's stack until its idle entry releases
    # it. A child exiting on core 0 meanwhile must not start the parent on
    # that stack; kernel_process_child_exit's direct start asks
    # scheduled_process_start_check, whose owner read is the check.
    # The hold is for a process blocked in wait4 alone. It is longer than a
    # tick, and every tick wakes an in-place ppoll: held for a poller, a core
    # found it Ready again each time, took it first, and never ran the process
    # whose write it waited for (/lib/syscall-fixture's exit wakes).
    "609": {
        "spin": None,
        "prepare": [
            (RACE_609_ENTRY[0], RACE_609_ENTRY[1],
             RACE_609_ENTRY[1]
             + "    let race_609_guard = process_run_lock();\n"
             "    let race_609_wait4: bool = scheduled_process_wait_reason_of_locked(\n"
             "        race_609_guard, execution_state[execution_cpu].stack_handle) ==\n"
             "            ProcessWaitReason::ChildExit;\n"
             "    process_run_unlock(race_609_guard);\n"
             "    if (race_609_wait4) {\n"
             + "".join("    " + line for line in
                       spin("609", True).splitlines(keepends=True))
             + "    }\n"),
        ],
        "check": ("kernel/process.tkb",
                  "    let record: &mut ProcessRecord = scheduled_process_record_owned(owner);\n"
                  "    if (process_schedule_stack_owner(guard, &record.schedule) != PROCESS_STACK_UNOWNED) {\n"
                  "        return ScheduledProcessStartCheck::Standing(state);\n"
                  "    }\n"
                  "    scheduled_process_locked_state_drop(state);\n"
                  "    return ScheduledProcessStartCheck::Startable(\n"
                  "        scheduled_process_startable_state(owner));\n"
                  "}\n"
                  "\n"
                  "// The same for a process this CPU itself stands on:",
                  "    scheduled_process_locked_state_drop(state);\n"
                  "    return ScheduledProcessStartCheck::Startable(\n"
                  "        scheduled_process_startable_state(owner));\n"
                  "}\n"
                  "\n"
                  "// The same for a process this CPU itself stands on:"),
    },
    # GitHub issue #603: wait4 has recorded ChildExit and chosen to block,
    # and the child exits before the block is published. The block is
    # abandoned and the syscall rerun, and kernel_syscall_block_return must
    # drop the marker, or the process is later Ready and refused everywhere.
    "603": {
        "spin": ("kernel/process.tkb",
                 "fn kernel_process_block_wait4(current_authority: ProcessCurrent[current_process, ProcessState::Running], current: borrow FrameRef[process, level])\n"
                 "        -> BlockSwitch {\n",
                 False),
        # wait4's decision lives in the record's decision cell now, and the wait
        # is the payload of the state that has it, so an abandoned block
        # leaves nothing and no transition can leave a Running process
        # holding ChildExit. The reverted kernel needs a writer inside the
        # state cell's own file to put the marker back -- the boundary that
        # now prevents it -- and drops the clear. The marker names no child,
        # so after the yield the process is Ready with a wait4 continuation
        # nobody can satisfy, as before.
        "check": [
            ("kernel/syscall.tkb",
             "            if (reason == ProcessWaitReason::ChildExit) {\n"
             "                kernel_process_current_set_pending_block_locked(\n"
             "                    retry_guard, ProcessWaitReason::None);\n"
             "            }\n",
             ""),
            ("kernel/process_wait.tkb",
             "// A wake leaves nothing pending.\n",
             "fn process_state_reverted_mark(cell: &mut ProcessStateCell) {\n"
             "    (*cell).value = ProcessRecordState::Resuming(0);\n"
             "}\n"
             "\n"
             "// A wake leaves nothing pending.\n"),
            ("kernel/process.tkb",
             "            process_wait_decision_set_reason(current_authority,\n"
             "                                             ProcessWaitReason::ChildExit);\n",
             "            process_wait_decision_set_reason(current_authority,\n"
             "                                             ProcessWaitReason::ChildExit);\n"
             "            // The reverted kernel marks a wait4 continuation on a\n"
             "            // process that is still Running.\n"
             "            process_state_reverted_mark(\n"
             "                &scheduled_process_record_current(current_authority).state);\n"),
        ],
    },
    # GitHub issue #635: no window and no spin -- a control only. A terminal
    # settings change that makes queued bytes readable must wake a reader
    # already asleep in a read. The reverted kernel drops that wake, so the
    # reader sleeps on and the kernel's own bounded wait reports it. Only the
    # reverted kernel is built or run for this entry. The build refuses the
    # wake simply removed (#2868), so the reverted kernel ends the owed wake
    # without doing it.
    "635": {
        "spin": None,
        "check": ("kernel/syscall.tkb",
                  "            kernel_process_terminal_settings_wake(guard, owed);\n",
                  "            terminal_wake_owed_settle(owed);\n"),
    },
    # GitHub issue #633: wait4 has reaped a zombie and is about to return
    # its pid. A sibling exiting on another CPU meanwhile writes the
    # parent's last_child_pid (now last_reaped_pid). Returning the pid reaped is the check; the
    # reverted kernel returns last_child_pid read afterwards, as before,
    # and the shell waits for good for the child it was never told about.
    "633": {
        "spin": ("kernel/syscall.tkb",
                 "                match kernel_process_current_reap_pid(zombie_pid) {\n"
                 "                    ProcessReap::Reaped(reaped_status) => {\n",
                 False),
        # A child's exit no longer writes its parent's record, so the
        # reverted kernel also puts that write back.
        "check": [
            ("kernel/syscall.tkb",
             "                return syscall_wait4_resume(frame, zombie_pid, current_authority, status_word as usize);\n",
             "                return syscall_wait4_resume(frame,\n"
             "                    kernel_process_last_reaped_pid(current_authority), current_authority, status_word as usize);\n"),
            ("kernel/process.tkb",
             "    execution_state[execution_cpu].last_exited_child_pid =\n"
             "        scheduled_process_pid_of_handle(child);\n",
             "    execution_state[execution_cpu].last_exited_child_pid =\n"
             "        scheduled_process_pid_of_handle(child);\n"
             "    let reverted_guard = unsafe { process_run_guard_forge_unlocked() };\n"
             "    scheduled_process_family_live_locked(reverted_guard, parent).last_reaped_pid =\n"
             "        scheduled_process_pid_of_handle(child);\n"
             "    process_run_guard_discard_unlocked(reverted_guard);\n"),
            ("kernel/process.tkb",
             "status: ProcessEnd) -> ExitSwitch !{changes_witness_ProcessCurrent} {\n",
             "status: ProcessEnd) -> ExitSwitch !{changes_witness_ProcessCurrent} {\n"),
        ],
    },
}

# Delay each real secondary probe entry with IRQs masked: the host counter
# advances for 750 ms while this participant takes no ticks. This is a
# deterministic approximation of a descheduled vCPU, not cache/timing proof.
PROBE_ENTRIES = (
    "pool_contention", "freelist_contention", "page_contention",
    "asid_contention", "fd_refcount_contention", "pid_contention",
    "schedule_contention", "occupancy_drain",
    "console_contention", "init_once_contention", "tcp_connection_contention",
    "tcp_fixture_claim_contention",
    "world_stop_peer_probe", "pool_walk_contention", "ext2_mutation_contention",
    "signal_contention",
)
# GitHub issue #756: every probe runs on every online peer and takes the
# calling core's id.
PROBE_ARGS = {name: "core_id" for name in PROBE_ENTRIES}
# GitHub issue #1630: where each entry is called: the test root's
# kernel_idle_test_probes. #1627 moved the last one, the fd refcount probe,
# there from the idle loop.


def probe_site(name):
    """(file under kernel/, indentation) of the idle-loop call of NAME."""
    return "init/contention_probes.tkb", " " * 12


def probe_entry_delay(indent):
    return (
        f"{indent}let saved_probe_irq: usize = mutex_irq_save();\n"
        f"{indent}let delayed_probe_entry: u64 = counter_read();\n"
        f"{indent}#[expect(wall_clock_hold, reason = \"an injected race window holds this core for wall time\")]\n"
        f"{indent}while (counter_read() - delayed_probe_entry <\n"
        f"{indent}       (counter_frequency() >> 1) + (counter_frequency() >> 2)) {{}}\n"
        f"{indent}mutex_irq_restore(saved_probe_irq);\n")


# GitHub issue #854: in these probes a peer, once arrived, waits for core 0
# while core 0 still waits for the later peers. Every core above 1 is held a
# second 750 ms, so CPU 1 waits 48 of core 0's ticks: longer than a private
# 32-tick patience, which made a loaded host's late peer fail the probe.
STAGGERED_ENTRIES = ("console_contention", "ext2_mutation_contention")


def probe_entry_hold(name):
    indent = probe_site(name)[1]
    hold = probe_entry_delay(indent)
    if name in STAGGERED_ENTRIES:
        hold += (f"{indent}if (core_id >= 2) {{\n"
                 + probe_entry_delay(indent + "    ") + f"{indent}}}\n")
    return hold


WINDOWS["651"] = {
    "spin": None,
    "prepare": [
        (probe_site(name)[0],
         f"{probe_site(name)[1]}{name}_secondary_run({PROBE_ARGS.get(name, '')});\n",
         probe_entry_hold(name) +
         f"{probe_site(name)[1]}{name}_secondary_run({PROBE_ARGS.get(name, '')});\n")
        for name in PROBE_ENTRIES
    ],
    "check": ('lib/peer_tick_window.tkb',
 '    return kernel_tick_count_of(window.peer) - window.ticks_start.value <\n'
 '               window.tick_budget.ticks && wall_emergency_open(window.wall_start);\n',
 '    #[expect(peer_window_bound, reason = "the revert bounds the window by wall time")]\n'
 '    return counter_read() - window.wall_start.value <\n'
 '               (counter_frequency() >> 6) * (window.tick_budget.ticks as u64);\n'),
}
WINDOWS["651-no-peer"] = {
    "spin": None,
    "check": [
        (probe_site(name)[0],
         f"{probe_site(name)[1]}{name}_secondary_run({PROBE_ARGS.get(name, '')});\n",
         f"{probe_site(name)[1]}#[expect(fixed_core, reason = \"{FIXED_REASON}\")]\n"
         f"{probe_site(name)[1]}if (cpu_id() == 0) {{ {name}_secondary_run({PROBE_ARGS.get(name, '')}); }}\n")
        for name in PROBE_ENTRIES
    ] + [('kernel/occupancy_drain_evidence.tkb',
  '    match world_stop_begin(\n'
  '            &kernel_world_stop, online, WORLD_STOP_PROBE_SPINS) {\n',
  '    let chosen_stop = match atomic_word_load(&world_stop_resume_control) {\n'
  '        0 => { world_stop_begin_nonack_probe(\n'
  '            &kernel_world_stop, online, WORLD_STOP_PROBE_SPINS) }\n'
  '        _ => { world_stop_begin(\n'
  '            &kernel_world_stop, online, WORLD_STOP_PROBE_SPINS) }\n'
  '    };\n'
  '    match chosen_stop {\n'),
 ('kernel/occupancy_drain_evidence.tkb',
  'fn world_stop_probe() -> bool {\n',
  'let mut world_stop_resume_control: AtomicWord;\n'
  'let mut world_stop_resume_control_before: AtomicWord;\n'
  'let mut world_stop_resume_control_observed: AtomicWord;\n'
  'fn world_stop_probe() -> bool {\n'
  '    atomic_word_store(&world_stop_resume_control_before, secondary_tick_value());\n'
  '    if (atomic_word_load(&world_stop_resume_control) == 1) {\n'
  '        while (secondary_tick_value() == atomic_word_load(&world_stop_resume_control_before)) {}\n'
  '    }\n'),
 ('lib/peer_tick_window.tkb',
  'fn peer_tick_stamp_changed(',
  '// Overlay-only raw mint for the frozen observation and deliberately wrong '
  'baseline.\n'
  'fn peer_tick_stamp_control(peer: {0..<KERNEL_MAX_CORES as usize} @ p,\n'
  '                           raw: usize) -> PeerTickStamp[p] {\n'
  '    let mut stamp: PeerTickStamp[p] = { raw }; return stamp;\n'
  '}\n'
  'fn peer_tick_stamp_changed('),
 ('lib/occupancy.tkb',
  '    let mut baseline: PeerTickStamp[p] = peer_tick_stamp(peer);\n',
  '    atomic_word_store(&world_stop_resume_control_observed, kernel_tick_count_of(peer));\n'
  '    let mut baseline: PeerTickStamp[p] = peer_tick_stamp(peer);\n'),
 ('lib/occupancy.tkb',
  '    let mut now: PeerTickStamp[p] = peer_tick_stamp(ticket.core);\n',
  '    let mut now: PeerTickStamp[p] = peer_tick_stamp(ticket.core);\n'
  '    if (atomic_word_load(&world_stop_resume_control) == 1) {\n'
  '        now = peer_tick_stamp_control(ticket.core, '
  'atomic_word_load(&world_stop_resume_control_observed));\n'
  '    }\n'),
 ('kernel/signal_contention_evidence.tkb',
  'private fn signal_probe_round(round: usize, locked: bool) -> usize\n'
  ' {\n',
  'let mut signal_round_control: AtomicWord;\n'
  'private fn signal_probe_round(round: usize, locked: bool) -> usize\n'
  ' {\n'
  '    atomic_word_fetch_add(&signal_round_control, 1);\n'),
 ('init/contention_probes.tkb',
  '        kernel_boot_log(bs"world stop from a peer: failed\\n");\n    }\n}\n',
  '        kernel_boot_log(bs"world stop from a peer: failed\\n");\n'
  '    }\n'
  '    atomic_word_store(&world_stop_resume_control, 1);\n'
  '    if (world_stop_probe() == false) {\n'
  '        kernel_boot_log(bs"world stop resume control: refused\\n");\n'
  '    } else {\n'
  '        kernel_boot_log(bs"world stop resume control: admitted\\n");\n'
  '    }\n'
  '    kernel_boot_log(bs"signal phase control attempts: ");\n'
  '    uart_put_udec(atomic_word_load(&signal_round_control));\n'
  '    kernel_boot_log(bs"\\n");\n'
  '    kernel_boot_log(bs"probe-ticks: missing-peer controls complete\\n");\n'
  '    while (true) { cpu_wait_for_interrupt(); }\n'
  '}\n')],
}
# This overlay delays one real visit without changing the drain or reuse policy.
SIGNAL_DRAIN_FILE = "kernel/signal_contention_evidence.tkb"
WINDOWS["1517-admitted-drain"] = {
    "spin": None,
    "check": [],
    "prepare": [
        (SIGNAL_DRAIN_FILE,
         "    let bit: u64 = signal_probe_peer_bit(cpu);\n",
         "    #[expect(fixed_core, reason = \"an injected race window runs on a named core\")]\n"
         "    if (cpu == 1) {\n"
         "        kernel_boot_log(bs\"signal drain fixture: peer admitted\\n\");\n"
         "    }\n"
         "    let bit: u64 = signal_probe_peer_bit(cpu);\n"),
        (SIGNAL_DRAIN_FILE,
         "    signal_probe_leave(visit);\n",
         "    #[expect(fixed_core, reason = \"an injected race window runs on a named core\")]\n"
         "    if (cpu == 1) {\n"
         "        let signal_drain_fixture_start: u64 = counter_read();\n"
         "        #[expect(wall_clock_hold, reason = \"an injected race window holds this core for wall time\")]\n"
         "        while ((atomic_word_load(&signal_probe_gate) & SIGNAL_PROBE_GATE_STATE) != 3 &&\n"
         "               counter_read() - signal_drain_fixture_start < counter_frequency() * 15) {}\n"
         "    }\n"
         "    signal_probe_leave(visit);\n"
         "    #[expect(fixed_core, reason = \"an injected race window runs on a named core\")]\n"
         "    if (cpu == 1) {\n"
         "        if ((atomic_word_load(&signal_probe_gate) & SIGNAL_PROBE_GATE_STATE) == 3) {\n"
         "            kernel_boot_log(bs\"signal drain fixture: peer left abandoned record\\n\");\n"
         "        } else {\n"
         "            kernel_boot_log(bs\"signal drain fixture: departure did not preserve abandonment\\n\");\n"
         "        }\n"
         "    }\n"),
        (SIGNAL_DRAIN_FILE,
         "    atomic_word_store(&signal_probe_gate, SIGNAL_PROBE_OPEN);\n",
         "    kernel_boot_log(bs\"signal drain fixture: opened\\n\");\n"
         "    atomic_word_store(&signal_probe_gate, SIGNAL_PROBE_OPEN);\n"),
        (SIGNAL_DRAIN_FILE,
         "    signal_probe_reset(drained);\n",
         "    kernel_boot_log(bs\"signal drain fixture: reset\\n\");\n"
         "    signal_probe_reset(drained);\n"),
    ],
}

WINDOWS["651-resume-old"] = {
    "spin": None,
    "check": WINDOWS["651-no-peer"]["check"] + [('lib/occupancy.tkb',
  '    let mut baseline: PeerTickStamp[p] = peer_tick_stamp(peer);\n',
  '    let mut baseline: PeerTickStamp[p] = peer_tick_stamp_control(\n'
  '        peer, atomic_word_load(&world_stop_resume_control_before));\n'),
 ('kernel/signal_contention_evidence.tkb',
  '        if (missed == false) {\n'
  '            let mut verdict: usize = 0;\n',
  '        if (missed == false || true) {\n'
  '            let mut verdict: usize = 0;\n')],
}


STALL_PROBE_FILE = "kernel/stall_probe.tkb"
STALL_PROBE_OFF = "const KERNEL_STALL_PROBES: usize = 0;\n"
STALL_PROBE_ON = "const KERNEL_STALL_PROBES: usize = 1;\n"


def replace_once(path: Path, before: str, after: str) -> None:
    source = path.read_text(encoding="ascii")
    try:
        edited = layout_replace_once(source, before, after)
    except AnchorCountError as count:
        raise SystemExit(
            f"expected exactly one race-window edit in {path}, found {count}") from None
    path.write_text(edited, encoding="ascii")

# GitHub issue #1211/#1216: the RX handler's line end has woken the reader
# and queued the echo under the run lock; the echo leaves only in
# uart_terminal_resume_output, after the lock is let go. Held here, the
# reader on its own core finishes the read and writes, finds the echo
# pending, and sleeps on UartTx; the resume drain then gives it its room
# outside the TX interrupt. --revert removes the owed wake's TXIM enable,
# and the writer sleeps beside an empty queue.
# GitHub issue #1194's negative control: the hand-made frame's SPSR says EL0t
# rather than EL1h. The restore then takes the El0 path and erets to EL0 at
# kernel text, which must stop the boot rather than reach the landing.
WINDOWS["1194-el0-spsr"] = {
    "spin": None,
    "check": ("kernel/process.tkb",
              "    unsafe { arch_el1_resume_probe_fill(frame, generation, state); }\n",
              "    unsafe { arch_el1_resume_probe_fill(frame, generation, 0); }\n"),
}

# #1626 (ii)'s negative control: the idle pass never drains the inode retry
# queue, so the deferred reclaim /bin/protocol-trace waits for never comes.
WINDOWS["1626-no-idle-reclaim"] = {
    "spin": None,
    "check": ("kernel/syscall.tkb",
              "    if (ext2_inode_retry_pending() == false) { return; }\n",
              "    if (ext2_inode_retry_pending() == false || true) { return; }\n"),
}

# #638 stage 8's negative control: the IRQ return ignores the preempt count, so
# a tick switches away from a span. The count must stop that being silent.
WINDOWS["638-no-consult"] = {
    "spin": None,
    "check": ("kernel/process.tkb",
              "    let address: usize = frame_ref_address(frame);\n"
              "    // The frame in hand, on the stack that the tick interrupted.\n"
              "    let PreemptCount::Zero(proof) = unsafe { preempt_count_zero_at(address) } else {",
              "    let PreemptCount::Zero(proof) = PreemptCount::Zero(unsafe { preempt_count_zero_adopt() }) else {"),
}

# On-demand value-domain control for the scheduler's real PID0 publication
# probe. The ordinary boot is the positive run; this restores the old zero
# discriminator in the one decoder of the current/stack readers.
WINDOWS["638-zero-pid"] = {
    "spin": None,
    "check": ("kernel/process.tkb",
              "    if (word == 0) { return none; }\n",
              "    if (word <= 1) { return none; }\n"),
}

# GitHub issue #1211: the RX interrupt has echoed a line end, and its resume
# drain, which empties the queue, waits until a writer has gone to sleep on the
# pending echo (GitHub issue #2512). Not every line has a writer behind it, so
# a wait gives up after a second, and after 62 ms once the two have met.
RACE_1211_BLOCK = (
    "fn scheduled_process_block(\n"
    "        guard: borrow ProcessRunGuard[&scheduled_process_run_lock],\n"
    "        owner: borrow ScheduledProcessOwner[process],\n"
    "        state: sink ScheduledProcessState[process, ProcessState::Running],\n"
    "        reason: ProcessWaitReason)\n"
    "        -> ScheduledProcessLockedState[process, ProcessState::Blocked] "
    "!{changes_witness_ProcessCurrent, changes_witness_CowMappingLoan} {\n")
WINDOWS["1211"] = {
    "spin": None,
    "words": ("let mut race_1211_slept: AtomicWord;\n"
              "let mut race_1211_met: AtomicWord;\n"),
    "prepare": [
        ("init/init_process.tkb",
         "    terminal_io_receive(guard, c);\n"
         "    process_run_unlock(guard);\n",
         "    terminal_io_receive(guard, c);\n"
         "    process_run_unlock(guard);\n"
         "    // race window 1211 (scripts/build_qemu_race_window.py)\n"
         "    if ((c == 10 || c == 13) && terminal_echo_pending()) {\n"
         "        atomic_word_store(&race_1211_slept, 0);\n"
         "        let race_1211_start: u64 = counter_read();\n"
         "        let mut race_1211_limit: u64 = counter_frequency();\n"
         "        if (atomic_word_load(&race_1211_met) != 0) { race_1211_limit = race_1211_limit >> 4; }\n"
         "        #[expect(wall_clock_hold, reason = \"an injected race window holds this core until a writer sleeps\")]\n"
         "        while (atomic_word_load(&race_1211_slept) == 0 &&\n"
         "               counter_read() - race_1211_start < race_1211_limit) { }\n"
         "        if (atomic_word_load(&race_1211_slept) != 0) {\n"
         "            atomic_word_store(&race_1211_met, 1);\n"
         f"            {HELD}\n"
         "        }\n"
         "    }\n"),
        ("kernel/process.tkb", RACE_1211_BLOCK,
         RACE_1211_BLOCK +
         "    if (reason == ProcessWaitReason::UartTx) { atomic_word_store(&race_1211_slept, 1); }\n"),
    ],
    "check": ("printk/log.tkb",
              "    if (atomic_word_load(&kernel_log_tx_writer_wake_owed) != 0) { uart_tx_irq_enable(); }\n",
              ""),
}

# GitHub issue #905: #863's negative control. A tick-wake that runs only
# once its core's PREVIOUS tick was already at or past the earliest deadline
# wakes every deadline sleeper one tick late. The peer_sleep_mask view reads
# the waking tick's record and must refuse that wake as not the first tick
# after the deadline, which shows its verdict discriminates.
WINDOWS["905-late-wake"] = {
    "spin": None,
    "check": ("kernel/process.tkb",
              "    kernel_process_tick_wake_note(core, now);\n"
              "    if (due == 0 || now < due) { return; }\n",
              "    kernel_process_tick_wake_note(core, now);\n"
              "    if (due == 0 ||\n"
              "        atomic_u64_cell_load(&kernel_process_tick_wake_tick_before[core]) < due) { return; }\n"),
}

# GitHub issue #1339: the session mode claimed by a load and a store instead of
# a compare-and-swap, the two held apart until both of two writers released
# together have passed the load. kernelcheck-profile-qemu must then see two
# winners, of a stop and of a start: without the hold the window is nanoseconds
# and the same fixture passes. The fixture also starts and stops a session with
# one writer; the sample count of its start tells the two apart, and one that
# is alone does not wait.
RACE_1339_MEET = (
    "// race window 1339-load-store (scripts/build_qemu_race_window.py)\n"
    "let mut race_1339_started: AtomicWord;\n"
    "let mut race_1339_stopped: AtomicWord;\n"
    "let mut race_1339_samples: AtomicWord;\n"
    "\n"
    "// The first of a pair waits for the second. A first that waited in vain\n"
    "// counts for both, so that the next pair starts even.\n"
    "fn race_1339_meet(arrived: &AtomicWord) {\n"
    "    let ticket: usize = atomic_word_fetch_add(arrived, 1);\n"
    "    if ((ticket & 1) != 0) { return; }\n"
    "    let start: u64 = counter_read();\n"
    "    #[expect(wall_clock_hold, reason = \"an injected race window holds this core until its peer has loaded\")]\n"
    "    while (atomic_word_load(arrived) == ticket + 1 &&\n"
    f"           counter_read() - start < counter_frequency() * {MEET_LIMIT_SECONDS}) {{ }}\n"
    "    if (atomic_word_load(arrived) == ticket + 1) { atomic_word_store(arrived, ticket + 2); }\n"
    "}\n"
    "\n")
WINDOWS["1339-load-store"] = {
    "spin": None,
    "words": RACE_1339_MEET,
    "check": [
        ("kernel/profile_session.tkb",
         "    if (atomic_word_compare_exchange(&profile_session_mode, PROFILE_MODE_IDLE,\n"
         "                                     PROFILE_MODE_STARTING) == false &&\n"
         "        atomic_word_compare_exchange(&profile_session_mode, PROFILE_MODE_STOPPED,\n"
         "                                     PROFILE_MODE_STARTING) == false) {\n"
         "        return ProfileStartResult::Busy;\n"
         "    }\n",
         "    let race_window_mode: usize = atomic_word_load(&profile_session_mode);\n"
         "    if (race_window_mode != PROFILE_MODE_IDLE &&\n"
         "        race_window_mode != PROFILE_MODE_STOPPED) {\n"
         "        return ProfileStartResult::Busy;\n"
         "    }\n"
         "    atomic_word_store(&race_1339_samples, samples);\n"
         f"    if (samples == {TWO_WRITER_START.split()[2]}) {{ race_1339_meet(&race_1339_started); }}\n"
         "    atomic_word_store(&profile_session_mode, PROFILE_MODE_STARTING);\n"),
        ("kernel/profile_session.tkb",
         "    if (atomic_word_compare_exchange(&profile_session_mode, PROFILE_MODE_SAMPLING,\n"
         "                                     PROFILE_MODE_STOPPED) == false) {\n"
         "        return false;\n"
         "    }\n",
         "    if (atomic_word_load(&profile_session_mode) != PROFILE_MODE_SAMPLING) {\n"
         "        return false;\n"
         "    }\n"
         f"    if (atomic_word_load(&race_1339_samples) == {TWO_STOPPER_START.split()[2]}) {{\n"
         "        race_1339_meet(&race_1339_stopped);\n"
         "    }\n"
         "    atomic_word_store(&profile_session_mode, PROFILE_MODE_STOPPED);\n"),
    ],
}


# GitHub issue #1481: the selected EL0 fatal-signal reap of an inherited
# connection that another core holds. The armed kernel lets a peer take the
# connection's lock just before the reaping task's first try, so the task
# must register, park on the reserved idle continuation and be woken by the
# peer's release; it prints one line with the counts, which the lane
# requires. The revert drops the waiter's pending-wake publication in that
# path only, so the release wakes nobody and the killed child stays Blocked
# in task-mutex; the holder then names the lost wake and stops at once
# rather than leave the suite to its stall timeout.
RACE_1481_HOLDER = """
// race window 1481-selected-busy (scripts/build_qemu_race_window.py)
let mut race_1481_state: AtomicWord;
let mut race_1481_slot: AtomicWord;
let mut race_1481_generation: AtomicWord;
let mut race_1481_busy: AtomicWord;
let mut race_1481_resumed: AtomicWord;
let mut race_1481_released: AtomicWord;

fn race_1481_is_armed(cpu: {0..<KERNEL_MAX_CORES as usize}) -> bool {
    #[expect(fixed_core, reason = "an injected race window runs on a named core")]
    return cpu != 0 && atomic_word_load(&race_1481_state) == 1;
}

// One peer claims the request, holds the connection until the reaper has
// seen it Busy and about 31 ms more, then releases it.
fn race_1481_secondary_run(cpu: usize) {
    match atomic_word_compare_swap_acq_rel(&race_1481_state, 1, 2) {
        CasResult::Swapped => {}
        CasResult::Observed(seen) => { return; }
    }
    match tcp_connection_try_take(atomic_word_load(&race_1481_slot),
                                  atomic_word_load(&race_1481_generation)) {
        TcpConnectionTryTakeResult::Missing => { atomic_word_store(&race_1481_state, 4); }
        TcpConnectionTryTakeResult::Busy => { atomic_word_store(&race_1481_state, 4); }
        TcpConnectionTryTakeResult::Ready(owner) => {
            atomic_word_store(&race_1481_state, 3);
            let start: u64 = counter_read();
            #[expect(wall_clock_hold, reason = "an injected race window holds this core for wall time")]
            while (atomic_word_load(&race_1481_busy) == 0 &&
                   counter_read() - start < counter_frequency()) {}
            let held: u64 = counter_read();
            #[expect(wall_clock_hold, reason = "an injected race window holds this core for wall time")]
            while (counter_read() - held < (counter_frequency() >> 5)) {}
            atomic_word_store(&race_1481_released, 1);
            tcp_connection_put(owner);
            // A lost wake would leave the suite to its stall timeout; stop
            // within about two seconds instead, naming it.
            let released: u64 = counter_read();
            #[expect(wall_clock_hold, reason = "an injected race window holds this core for wall time")]
            while (atomic_word_load(&race_1481_resumed) == 0 &&
                   counter_read() - released < (counter_frequency() << 1)) {}
            if (atomic_word_load(&race_1481_resumed) == 0) {
                kernel_boot_log(bs"race-window 1481: no same-task wake after the release\\n");
                kernel_invariant_stop();
            }
        }
    }
}

// The reaper asks a peer to hold this connection, once per boot.
fn race_1481_hold(slot: usize, generation: usize) {
    if (atomic_word_load(&race_1481_state) != 0) { return; }
    atomic_word_store(&race_1481_slot, slot);
    atomic_word_store(&race_1481_generation, generation);
    atomic_word_store(&race_1481_state, 1);
    let start: u64 = counter_read();
    #[expect(wall_clock_hold, reason = "an injected race window holds this core for wall time")]
    while (atomic_word_load(&race_1481_state) < 3 &&
           counter_read() - start < counter_frequency()) {}
    if (atomic_word_load(&race_1481_state) != 3) {
        atomic_word_store(&race_1481_state, 0);
    }
}

fn race_1481_report() {
    if (atomic_word_load(&race_1481_state) != 3) { return; }
    atomic_word_store(&race_1481_state, 5);
    kernel_boot_log(bs"race-window 1481: selected fatal reap busy=");
    uart_put_udec(atomic_word_load(&race_1481_busy));
    kernel_boot_log(bs" resumed=");
    uart_put_udec(atomic_word_load(&race_1481_resumed));
    kernel_boot_log(bs" released=");
    uart_put_udec(atomic_word_load(&race_1481_released));
    kernel_boot_log(bs" landed same task\\n");
}

"""

RACE_1481_REAP = (
    "                        let (address, generation) = unified_connection_key(handle);\n"
    "{hold}"
    "                        let taken = match tcp_connection_first_try(address, generation) {\n"
    "                            TcpConnectionFirstTry::Missing => { TcpConnectionTakeResult::Missing }\n"
    "                            TcpConnectionFirstTry::Ready(owner) => { TcpConnectionTakeResult::Ready(owner) }\n"
    "                            TcpConnectionFirstTry::Busy(pin) => {\n"
    "                                let ProcessRunningHere::Running(waiting) = resumed_here else {\n"
    "                                    ProcessRunningHere::Idle => {\n"
    "                                        tcp_connection_abandon_wait_pin(pin);\n"
    "                                        return SelectedFdReap::Idle;\n"
    "                                    }\n"
    "                                };\n"
    "                                let mut original: ProcessWaitIdentity = kernel_process_ext2_wait_begin(waiting);\n"
    "                                let take = tcp_connection_take_parked_reserved(")

RACE_1481_PARK = (
    "    match trial_process_close_park(reserved, words, frame, current, ProcessWaitReason::TaskMutex, 15) {\n"
    "        TrialClosePark::Retry(retry) => { process_current_end(retry); }\n"
    "        TrialClosePark::Resumed(landing) => {\n")

RACE_1481_WAIT = (
    "    while (kernel_process_ext2_keyed_wait_prepare(original, key)) {\n"
    "{publish}"
    "        match tcp_connection_try_take_published(pin, published) {\n"
    "            TcpConnectionPinnedTry::Missing => {\n"
    "                kernel_process_ext2_keyed_wait_clear(original);\n"
    "                return TcpReservedTake::Missing;\n")
RACE_1481_PUBLISH = "        let published = tcp_connection_publish_waiter(pin);\n"
# A retry takes the publication (#2868), so the reverted kernel names it
# published and stores nothing.
RACE_1481_UNPUBLISHED = "        let published = view TcpWaiterPublished;\n"

WINDOWS["1481-selected-busy"] = {
    "spin": None,
    "prepare": [
        ("net/tcp.tkb",
         "must_use variant TcpReservedTake {\n",
         RACE_1481_HOLDER + "must_use variant TcpReservedTake {\n"),
        ("net/tcp.tkb",
         "            TcpConnectionPinnedTry::Busy(retry) => { pin = retry; }\n"
         "        }\n"
         "        if (kernel_process_task_mutex_park_reserved(",
         "            TcpConnectionPinnedTry::Busy(retry) => {\n"
         "                let race_1481_seen: usize = atomic_word_fetch_add(&race_1481_busy, 1);\n"
         "                pin = retry;\n"
         "            }\n"
         "        }\n"
         "        if (kernel_process_task_mutex_park_reserved("),
        ("kernel/process.tkb", RACE_1481_PARK,
         RACE_1481_PARK + "            let race_1481_seen: usize = atomic_word_fetch_add(&race_1481_resumed, 1);\n"),
        ("kernel/syscall.tkb",
         RACE_1481_REAP.replace("{hold}", ""),
         RACE_1481_REAP.replace(
             "{hold}", "                        race_1481_hold(address, generation);\n")),
        ("kernel/syscall.tkb",
         "    return kernel_syscall_exit_child_after_fds(current, end);\n",
         "    race_1481_report();\n"
         "    return kernel_syscall_exit_child_after_fds(current, end);\n"),
        ("init/contention_probes.tkb",
         "        if (world_stop_peer_probe_is_armed(core_id)) {\n",
         "        if (race_1481_is_armed(core_id)) {\n"
         "            race_1481_secondary_run(core_id);\n"
         "        }\n"
         "        if (world_stop_peer_probe_is_armed(core_id)) {\n"),
    ],
    "check": ("net/tcp.tkb",
              RACE_1481_WAIT.replace("{publish}", RACE_1481_PUBLISH),
              RACE_1481_WAIT.replace("{publish}", RACE_1481_UNPUBLISHED)),
}


# GitHub issue #1481, maintainer D1 option (b): a refused TaskMutex wait
# registration in the selected EL0 fatal reap must not stop the kernel. The
# armed kernel holds the inherited connection on a peer as above, then
# refuses the reaper's first registration once. The selected hook must put
# SIGKILL back pending with the connection's fd still attached and resume
# the child, whose next return to EL0 ends it; the payload then requires
# its SIGKILL status and the suite goes on. The revert consumes the signal
# on refusal instead, so the probe finds nothing pending and stops at once,
# naming it.
RACE_1481R_HOLDER = """
// race window 1481-selected-refused (scripts/build_qemu_race_window.py)
let mut race_1481_state: AtomicWord;
let mut race_1481_slot: AtomicWord;
let mut race_1481_generation: AtomicWord;
let mut race_1481_refused: AtomicWord;
let mut race_1481_process: AtomicWord;
let mut race_1481_fd: AtomicWord;

fn race_1481_is_armed(cpu: {0..<KERNEL_MAX_CORES as usize}) -> bool {
    #[expect(fixed_core, reason = "an injected race window runs on a named core")]
    return cpu != 0 && atomic_word_load(&race_1481_state) == 1;
}

// One peer holds the connection until the reaper's registration has been
// refused (or a second has passed), then releases it for the retry.
fn race_1481_secondary_run(cpu: usize) {
    match atomic_word_compare_swap_acq_rel(&race_1481_state, 1, 2) {
        CasResult::Swapped => {}
        CasResult::Observed(seen) => { return; }
    }
    match tcp_connection_try_take(atomic_word_load(&race_1481_slot),
                                  atomic_word_load(&race_1481_generation)) {
        TcpConnectionTryTakeResult::Missing => { atomic_word_store(&race_1481_state, 4); }
        TcpConnectionTryTakeResult::Busy => { atomic_word_store(&race_1481_state, 4); }
        TcpConnectionTryTakeResult::Ready(owner) => {
            atomic_word_store(&race_1481_state, 3);
            let start: u64 = counter_read();
            #[expect(wall_clock_hold, reason = "an injected race window holds this core for wall time")]
            while (atomic_word_load(&race_1481_refused) == 0 &&
                   counter_read() - start < counter_frequency()) {}
            tcp_connection_put(owner);
        }
    }
}

fn race_1481_hold(slot: usize, generation: usize) {
    if (atomic_word_load(&race_1481_state) != 0) { return; }
    atomic_word_store(&race_1481_slot, slot);
    atomic_word_store(&race_1481_generation, generation);
    atomic_word_store(&race_1481_state, 1);
    let start: u64 = counter_read();
    #[expect(wall_clock_hold, reason = "an injected race window holds this core for wall time")]
    while (atomic_word_load(&race_1481_state) < 3 &&
           counter_read() - start < counter_frequency()) {}
    if (atomic_word_load(&race_1481_state) != 3) {
        atomic_word_store(&race_1481_state, 0);
    }
}

fn race_1481_note(process: usize, fd: usize) {
    if (atomic_word_load(&race_1481_state) != 3) { return; }
    atomic_word_store(&race_1481_process, process);
    atomic_word_store(&race_1481_fd, fd);
}

// False exactly once, for the held connection's first registration.
fn race_1481_admit() -> bool {
    if (atomic_word_load(&race_1481_state) != 3) { return true; }
    match atomic_word_compare_swap_acq_rel(&race_1481_refused, 0, 1) {
        CasResult::Swapped => { return false; }
        CasResult::Observed(seen) => { return true; }
    }
}

// Runs in the refused arm, after the signal went back and before the
// frame resumes: take the fatal signal and put it back, and look the fd up.
fn race_1481_refused_observe() {
    if (atomic_word_load(&race_1481_refused) != 1) { return; }
    atomic_word_store(&race_1481_refused, 2);
    let mut pending: usize = 0;
    match kernel_process_current_termination_signal_take() {
        ProcessSignalPendingResult::Missing => {}
        ProcessSignalPendingResult::Pending(probe) => {
            pending = taken_signal_number(probe);
            taken_signal_restore(probe);
        }
    }
    let mut attached: usize = 0;
    match unified_socket_lookup(atomic_word_load(&race_1481_process),
                                atomic_word_load(&race_1481_fd), UnifiedFdKind::Connection) {
        UnifiedSocketResult::Missing => {}
        UnifiedSocketResult::Found(handle) => { attached = 1; }
    }
    if (pending != 9) {
        kernel_boot_log(bs"race-window 1481: refused registration consumed the fatal signal\\n");
        kernel_invariant_stop();
    }
    kernel_boot_log(bs"race-window 1481: refused registration left signal ");
    uart_put_udec(pending);
    kernel_boot_log(bs" pending, fd attached=");
    uart_put_udec(attached);
    kernel_boot_log(bs"\\n");
}

"""

RACE_1481R_RESTORE = "                    let rearmed = selected_fatal_signal_put_back(ending);\n"
# The first lines of the retry that both arms of a refusal reach.
RACE_1481R_RETRY = "        rearmed: SelectedSignalRearmed) {\n"

WINDOWS["1481-selected-refused"] = {
    "spin": None,
    "prepare": [
        ("net/tcp.tkb",
         "must_use variant TcpReservedTake {\n",
         RACE_1481R_HOLDER + "must_use variant TcpReservedTake {\n"),
        ("net/tcp.tkb",
         RACE_1481_WAIT.replace("{publish}", RACE_1481_PUBLISH),
         RACE_1481_WAIT.replace("{publish}", RACE_1481_PUBLISH).replace(
             "    while (kernel_process_ext2_keyed_wait_prepare(original, key)) {\n",
             "    while (race_1481_admit() && kernel_process_ext2_keyed_wait_prepare(original, key)) {\n")),
        ("kernel/syscall.tkb",
         RACE_1481_REAP.replace("{hold}", ""),
         RACE_1481_REAP.replace(
             "{hold}", "                        race_1481_hold(address, generation);\n"
                       "                        race_1481_note(process_key, fd);\n")),
        ("kernel/syscall.tkb",
         RACE_1481R_RETRY,
         RACE_1481R_RETRY + "    race_1481_refused_observe();\n"),
        ("init/contention_probes.tkb",
         "        if (world_stop_peer_probe_is_armed(core_id)) {\n",
         "        if (race_1481_is_armed(core_id)) {\n"
         "            race_1481_secondary_run(core_id);\n"
         "        }\n"
         "        if (world_stop_peer_probe_is_armed(core_id)) {\n"),
    ],
    # The retry takes evidence that the signal is pending again (#2868), so
    # the reverted kernel claims it without putting the signal back.
    "check": ("kernel/syscall.tkb", RACE_1481R_RESTORE,
              "                    let race_1481_lost: usize = taken_signal_delivered(ending);\n"
              "                    let rearmed = view SelectedSignalRearmed;\n"),
}


# GitHub issue #1481 (D1): the refusal after a reserved park has landed.
# The armed kernel runs window 1481-selected-busy (the peer holds, the
# reaper parks and is woken on the same task) and then refuses the
# registration that the landed reaper makes next, once. The rest is
# 1481-selected-refused: the same probe line, the same clean SIGKILL exit,
# and the same revert, which consumes the signal.
RACE_1481L_EXTRA = (
    "let mut race_1481_refused: AtomicWord;\n"
    "let mut race_1481_process: AtomicWord;\n"
    "let mut race_1481_fd: AtomicWord;\n"
    + RACE_1481R_HOLDER[RACE_1481R_HOLDER.index("fn race_1481_note("):]
    .replace("if (atomic_word_load(&race_1481_state) != 3) { return true; }",
             "if (atomic_word_load(&race_1481_resumed) == 0) { return true; }"))

WINDOWS["1481-landed-refused"] = {
    "spin": None,
    "prepare": [
        (WINDOWS["1481-selected-busy"]["prepare"][0][0],
         WINDOWS["1481-selected-busy"]["prepare"][0][1],
         RACE_1481_HOLDER + RACE_1481L_EXTRA + "must_use variant TcpReservedTake {\n"),
        *WINDOWS["1481-selected-busy"]["prepare"][1:3],
        ("kernel/syscall.tkb",
         RACE_1481_REAP.replace("{hold}", ""),
         RACE_1481_REAP.replace(
             "{hold}", "                        race_1481_hold(address, generation);\n"
                       "                        race_1481_note(process_key, fd);\n")),
        *WINDOWS["1481-selected-refused"]["prepare"][3:],
        WINDOWS["1481-selected-refused"]["prepare"][1],
    ],
    "check": WINDOWS["1481-selected-refused"]["check"],
}


# GitHub issue #2181: a parent's reap clears an orphan's has_parent and then
# sets its orphaned. In /lib/syscall-fixture's orphan check a child that exits
# with status 118 outlives its parent, which its own parent then reaps. The
# child is held at the start of its exit until the reaper has done the first
# store, and the reaper holds before the second, still under the run lock. A
# child that reads the pair in one hold of that lock waits, and exits as an
# orphan.
#
# Each side waits for what the other has done, in race_2181_phase, not for a
# time (GitHub issue #2502):
#   the parent's exit waits until the child is held in its own (ARRIVED), so
#     no reap can come first;
#   a reaper, before it takes the run lock, asks the child to mask its
#     interrupts and waits for that (ASKED, MASKED). A tick taken by the child
#     after the first store would wait for the lock, and the reaper for it;
#   the reaper's hold ends when the child has read the pair (READ). With the
#     lock in use the child cannot read before the hold ends, so there it waits
#     until the child has seen the first store (SAW_CLEAR), and then the usual
#     62 ms for it to reach the lock.
# The control's read runs here, still masked, and kernel_process_is_child
# returns what it read.
# A held child stays Running: the kernel does not preempt EL1. The limits only
# end a boot whose window was missed; the hold is then not recorded, and the
# boot reports "armed hold never ran".
#
# The reverted control, 2181-unlocked, needs no image of its own:
# scripts/patch_reverted_control.py selects the read without the lock in this
# same armed kernel, and the child then takes PID 1's exit.
RACE_2181_STATUS = 118
RACE_2181_PARENT_STATUS = 21
RACE_2181_ARRIVED = 1
RACE_2181_ASKED = 2
RACE_2181_MASKED = 3
RACE_2181_SAW_CLEAR = 4
RACE_2181_READ = 5
RACE_2181_LIMIT_SECONDS = 20
RACE_2181_TAKE = (
    "    let unlink_guard = process_run_lock();\n"
    "    let taken = scheduled_process_exited_take(unlink_guard, child);\n")
REVERTED_2181_UNLOCKED = CONTROLS["2181-unlocked"]
RACE_2181_IS_CHILD = (
    "fn kernel_process_is_child(current_authority: "
    "borrow ProcessCurrent[current_process, current_phase]) -> bool {\n")
RACE_2181_EXIT = (
    "private fn kernel_syscall_exit_current_process_frame(\n"
    "        frame: borrow FrameRef[process, ExceptionLevel::El0],\n"
    "        current: sink ProcessCurrent[current_process, ProcessState::Running],\n"
    "        status: ProcessEnd) -> SyscallAction !{may_block, requires_irq_unmasked} {\n")
RACE_2181_MARK = (
    "        process_family_set_orphaned(guard, &orphan.family_flags, true);\n")
# The child reads and marks itself with no lock, as the control did before the
# fields moved behind the run lock's guard (GitHub issue #2135), so it forges
# one. The edits are statements, which the shared build can gate.
RACE_2181_FORGE = (
    "let race_2181_guard = unsafe { process_run_guard_forge_unlocked() };\n")
RACE_2181_DISCARD = "process_run_guard_discard_unlocked(race_2181_guard);\n"
RACE_2181_OWN = "scheduled_process_record_current({})"
RACE_2181_HAS_PARENT = (
    "process_family_has_parent(\n"
    "                    &" + RACE_2181_OWN + ".family_flags)")
RACE_2181_ORPHANED = (
    "process_family_orphaned(\n"
    "                    &" + RACE_2181_OWN + ".family_flags)")
WINDOWS["2181"] = {
    "spin": None,
    "words": ("let mut race_2181_phase: AtomicWord;\n"
              "let mut race_2181_child: AtomicWord;\n"
              "let mut race_2181_pid: AtomicWord;\n"),
    "check": [],
    "prepare": [
        ("kernel/process.tkb", RACE_2181_MARK,
         "        // race window 2181 (scripts/build_qemu_race_window.py)\n"
         "        if (process_state_kind(&orphan.state) == ProcessSlotState::Running &&\n"
         "            syscall_status_shell_code(\n"
         "                process_family_exit_status(guard, &orphan.family)) ==\n"
         f"                {RACE_2181_STATUS}) {{\n"
         f"            let mut race_2181_until: usize = {RACE_2181_SAW_CLEAR};\n"
         f"            if (atomic_word_load(&test_reverted_control) == {REVERTED_2181_UNLOCKED}) {{\n"
         f"                race_2181_until = {RACE_2181_READ};\n"
         "            }\n"
         "            let race_2181_start: u64 = counter_read();\n"
         "            #[expect(wall_clock_hold, reason = \"an injected race window holds this core until its peer has read\")]\n"
         "            while (atomic_word_load(&race_2181_phase) < race_2181_until &&\n"
         f"                   counter_read() - race_2181_start < counter_frequency() * {RACE_2181_LIMIT_SECONDS}) {{ }}\n"
         "            if (atomic_word_load(&race_2181_phase) >= race_2181_until) {\n"
         "                let race_window_start: u64 = counter_read();\n"
         "                #[expect(wall_clock_hold, reason = \"an injected race window holds this core for wall time\")]\n"
         "                while (counter_read() - race_window_start <\n"
         "                       (counter_frequency() >> 4)) {}\n"
         "            }\n"
         "        }\n" + RACE_2181_MARK),
        ("kernel/process.tkb", RACE_2181_TAKE,
         f"    if (atomic_word_load(&race_2181_phase) == {RACE_2181_ARRIVED}) {{\n"
         f"        atomic_word_store(&race_2181_phase, {RACE_2181_ASKED});\n"
         "    }\n"
         "    let race_2181_asked: u64 = counter_read();\n"
         "    #[expect(wall_clock_hold, reason = \"an injected race window holds this core until its peer has masked\")]\n"
         f"    while (atomic_word_load(&race_2181_phase) == {RACE_2181_ASKED} &&\n"
         f"           counter_read() - race_2181_asked < counter_frequency() * {RACE_2181_LIMIT_SECONDS}) {{ }}\n"
         + RACE_2181_TAKE),
        ("kernel/process.tkb", RACE_2181_IS_CHILD,
         RACE_2181_IS_CHILD +
         f"    if (atomic_word_load(&test_reverted_control) == {REVERTED_2181_UNLOCKED}) {{\n"
         f"        if (atomic_word_load(&race_2181_phase) == {RACE_2181_READ} &&\n"
         "            kernel_process_current_pid() == atomic_word_load(&race_2181_pid)) {\n"
         "            return atomic_word_load(&race_2181_child) != 0;\n"
         "        }\n"
         "        return " + RACE_2181_HAS_PARENT.format("current_authority") + " ||\n"
         "            " + RACE_2181_ORPHANED.format("current_authority") + ";\n"
         "    }\n"),
        # mark_holds counts only a loop that ends in `{}`: the 62 ms above,
        # which run only after the child has done its part. Each pass of the
        # child's wait reads the record again, through its lookup.
        ("kernel/syscall.tkb", RACE_2181_EXIT,
         RACE_2181_EXIT +
         f"    if (syscall_status_shell_code(status) == {RACE_2181_STATUS}) {{\n"
         "        " + RACE_2181_FORGE +
         "        process_family_set_exit_status(race_2181_guard,\n"
         "            &" + RACE_2181_OWN.format("current") + ".family, status);\n"
         "        " + RACE_2181_DISCARD +
         "        atomic_word_store(&race_2181_pid, kernel_process_current_pid());\n"
         f"        atomic_word_store(&race_2181_phase, {RACE_2181_ARRIVED});\n"
         "        let race_2181_held: u64 = counter_read();\n"
         "        #[expect(wall_clock_hold, reason = \"an injected race window holds this core until its peer asks\")]\n"
         f"        while (atomic_word_load(&race_2181_phase) != {RACE_2181_ASKED} &&\n"
         f"               counter_read() - race_2181_held < counter_frequency() * {RACE_2181_LIMIT_SECONDS}) {{ }}\n"
         "        let race_2181_saved: usize = mutex_irq_save();\n"
         f"        atomic_word_store(&race_2181_phase, {RACE_2181_MASKED});\n"
         "        let race_2181_masked: u64 = counter_read();\n"
         "        let mut race_2181_linked: bool = true;\n"
         "        #[expect(wall_clock_hold, reason = \"an injected race window holds this core until its peer has stored\")]\n"
         "        while (race_2181_linked &&\n"
         f"               counter_read() - race_2181_masked < counter_frequency() * {RACE_2181_LIMIT_SECONDS}) {{\n"
         "            race_2181_linked = " + RACE_2181_HAS_PARENT.format("current") + ";\n"
         "        }\n"
         "        if (race_2181_linked == false) {\n"
         f"            atomic_word_store(&race_2181_phase, {RACE_2181_SAW_CLEAR});\n"
         f"            if (atomic_word_load(&test_reverted_control) == {REVERTED_2181_UNLOCKED}) {{\n"
         "                let mut race_2181_answer: usize = 0;\n"
         "                if (" + RACE_2181_HAS_PARENT.format("current") + " ||\n"
         "                    " + RACE_2181_ORPHANED.format("current") + ") { race_2181_answer = 1; }\n"
         "                atomic_word_store(&race_2181_child, race_2181_answer);\n"
         f"                atomic_word_store(&race_2181_phase, {RACE_2181_READ});\n"
         "            }\n"
         "        }\n"
         "        mutex_irq_restore(race_2181_saved);\n"
         f"    }} else if (syscall_status_shell_code(status) == {RACE_2181_PARENT_STATUS}) {{\n"
         "        let race_2181_start: u64 = counter_read();\n"
         "        #[expect(wall_clock_hold, reason = \"an injected race window holds this core until its peer has arrived\")]\n"
         f"        while (atomic_word_load(&race_2181_phase) < {RACE_2181_ARRIVED} &&\n"
         f"               counter_read() - race_2181_start < counter_frequency() * {RACE_2181_LIMIT_SECONDS}) {{ }}\n"
         "    }\n"),
    ],
}


# GitHub issue #1802 (slice 4): one armed overlay for these windows, each
# hold gated by a test-root word the lane selects in a copy of the ELF
# (scripts/patch_reverted_control.py). With no window selected no hold runs.
# The #1481 windows rewrite the same anchors three ways, so they cannot share
# one tree and keep armed overlays of their own.
# Slice 5: the word is a bitmask, so one boot can arm several windows at once
# (KERNEL_QEMU_RACE_COMBINED in the Makefile). Every hold loop also records
# that it ran, and the test root reports each selected window at the end of
# the suite: "race-window NAME: armed hold ran" or "... never ran".
SHARED_ARMED = ("603", "609", "633", "678", "651", "1211", "1517-admitted-drain", "2181")
SHARED_WORD_FILE = "kernel/reverted_control.tkb"
SHARED_WORD_ANCHOR = "fn reverted_control_830_core0() -> bool {\n"
SHARED_USE_ANCHOR = 'use "kernel/lib/execution_model.tkb";\n'
SHARED_REPORT_FILE = "init/test_driver.tkb"
SHARED_REPORT_ANCHOR = "    kernel_console_measure_report();\n"
HELD_LINE = "race-window {name}: armed hold ran"
NEVER_LINE = "race-window {name}: armed hold never ran"


def shared_bit(name: str) -> int:
    """The bit of test_race_window that selects NAME in the shared kernel."""
    return 1 << SHARED_ARMED.index(name)


def shared_word() -> str:
    held = "".join(f"let mut race_window_held_{shared_bit(name)}: AtomicWord;\n"
                   for name in SHARED_ARMED)
    return (
        "// race windows (scripts/build_qemu_race_window.py --shared, #1802)\n"
        "let mut test_race_window: AtomicWord = "
        "atomic_word_initial(REVERTED_CONTROL_NONE);\n"
        + held + "".join(WINDOWS[name].get("words", "") for name in SHARED_ARMED) +
        "\n"
        "fn race_window_selected(bit: usize) -> bool {\n"
        "    return (atomic_word_load(&test_race_window) & bit) != 0;\n"
        "}\n"
        "\n")


def held_report(names, selected: str) -> str:
    out = "    // race windows held (scripts/build_qemu_race_window.py, #1802)\n"
    for name in names:
        bit = shared_bit(name)
        out += (
            f"    if ({selected.format(bit=bit)}) {{\n"
            f"        if (atomic_word_load(&race_window_held_{bit}) != 0) {{\n"
            f"            kernel_boot_log(bs\"{HELD_LINE.format(name=name)}\\n\");\n"
            "        } else {\n"
            f"            kernel_boot_log(bs\"{NEVER_LINE.format(name=name)}\\n\");\n"
            "        }\n"
            "    }\n")
    return out


def mark_holds(text: str, bit: int) -> str:
    """TEXT with a record after each hold loop (a line ending in `{}`), and
    in place of each HELD line."""
    out = []
    for line in text.splitlines(keepends=True):
        if line.strip() == HELD:
            indent = line[:len(line) - len(line.lstrip())]
            out.append(f"{indent}atomic_word_store(&race_window_held_{bit}, 1);\n")
            continue
        out.append(line)
        if line.rstrip().endswith(") {}"):
            indent = line[:len(line) - len(line.lstrip())]
            # The loop's continuation line is indented to its condition;
            # the record takes the indentation of the while.
            whiles = [l for l in out if l.lstrip().startswith("while (")]
            if whiles:
                indent = whiles[-1][:len(whiles[-1]) - len(whiles[-1].lstrip())]
            out.append(f"{indent}atomic_word_store(&race_window_held_{bit}, 1);\n")
    return "".join(out)


def gate(text: str, bit: int) -> str:
    """TEXT, whole statements, run only when window BIT is selected, with
    each hold it contains recorded."""
    if not text.strip():
        return text
    first = text.splitlines()[0]
    indent = first[:len(first) - len(first.lstrip())]
    return (f"{indent}if (race_window_selected({bit})) {{\n"
            + mark_holds(text, bit) + f"{indent}}}\n")


def gated_edit(before: str, after: str, bit: int):
    """The edit BEFORE -> AFTER with what it inserts gated on BIT."""
    at = after.find(before)
    if at < 0:
        raise SystemExit("shared race window: an armed edit does not keep its "
                         "anchor, so its insertion cannot be gated")
    return gate(after[:at], bit) + before + gate(after[at + len(before):], bit)


def mirror(source_kernel: Path, overlay_kernel: Path, edited_files) -> None:
    if overlay_kernel.exists():
        shutil.rmtree(overlay_kernel)
    overlay_kernel.mkdir(parents=True)
    for current, directories, files in os.walk(source_kernel):
        current_path = Path(current)
        target_dir = overlay_kernel / current_path.relative_to(source_kernel)
        target_dir.mkdir(parents=True, exist_ok=True)
        directories[:] = [name for name in directories
                          if name not in {".git", "build"}]
        for directory in directories:
            (target_dir / directory).mkdir(exist_ok=True)
        for name in files:
            relative_file = (current_path / name).relative_to(source_kernel)
            if relative_file.as_posix() in edited_files:
                continue
            (overlay_kernel / relative_file).symlink_to(current_path / name)
    for relative in edited_files:
        (overlay_kernel / relative).write_text(
            (source_kernel / relative).read_text(encoding="ascii"),
            encoding="ascii")


def build_shared(source_root: Path, overlay_root: Path) -> None:
    edits = []
    for name in SHARED_ARMED:
        window = WINDOWS[name]
        bit = shared_bit(name)
        for file, before, after in window.get("prepare", []):
            edits.append((file, before, gated_edit(before, after, bit)))
        if window["spin"] is not None:
            spin_file, anchor, peer_only = window["spin"]
            edits.append((spin_file, anchor,
                          anchor + gate(spin(name, peer_only), bit)))
    edits.append((SHARED_REPORT_FILE, SHARED_REPORT_ANCHOR,
                  held_report(SHARED_ARMED, "race_window_selected({bit})")
                  + SHARED_REPORT_ANCHOR))
    edited = {file for file, _, _ in edits} | {STALL_PROBE_FILE, SHARED_WORD_FILE}
    overlay_kernel = overlay_root / "kernel"
    mirror(source_root / "kernel", overlay_kernel, edited)
    replace_once(overlay_kernel / STALL_PROBE_FILE, STALL_PROBE_OFF, STALL_PROBE_ON)
    replace_once(overlay_kernel / SHARED_WORD_FILE, SHARED_WORD_ANCHOR,
                 shared_word() + SHARED_WORD_ANCHOR)
    replace_once(overlay_kernel / SHARED_WORD_FILE, SHARED_USE_ANCHOR,
                 SHARED_USE_ANCHOR + 'use "kernel/lib/atomic_word.tkb";\n')
    for file, before, after in edits:
        replace_once(overlay_kernel / file, before, after)


def main() -> None:
    args = sys.argv[1:]
    if len(args) == 3 and args[2] == "--shared":
        build_shared(Path(args[0]).resolve(), Path(args[1]).resolve())
        return
    revert = "--revert" in args
    args = [arg for arg in args if arg != "--revert"]
    if len(args) != 3 or args[2] not in WINDOWS:
        raise SystemExit("usage: build_qemu_race_window.py KERNEL_ROOT "
                         f"OVERLAY_ROOT {{{','.join(WINDOWS)}}} [--revert]")
    source_root = Path(args[0]).resolve()
    overlay_root = Path(args[1]).resolve()
    window = WINDOWS[args[2]]
    checks = window["check"]
    if isinstance(checks, tuple):
        checks = [checks]
    preparation = list(window.get("prepare", []))
    words = window.get("words", "")
    if words and args[2] in SHARED_ARMED:
        # A window that waits for its peer also reports whether they met, so
        # that a control whose window was missed is not taken for one that
        # passed.
        bit = shared_bit(args[2])
        preparation = [(file, before, mark_holds(after, bit))
                       for file, before, after in preparation]
        words += f"let mut race_window_held_{bit}: AtomicWord;\n"
        preparation.append((SHARED_REPORT_FILE, SHARED_REPORT_ANCHOR,
                            held_report([args[2]], "true") + SHARED_REPORT_ANCHOR))
    if words:
        preparation.append((SHARED_WORD_FILE, SHARED_WORD_ANCHOR,
                            words + SHARED_WORD_ANCHOR))
    edited_files = {check_file for check_file, _, _ in checks + preparation}
    # GitHub issue #665: every race-window kernel carries the stall probes,
    # which every other build compiles out.
    edited_files.add(STALL_PROBE_FILE)
    if window["spin"] is not None:
        spin_file, anchor, peer_only = window["spin"]
        edited_files.add(spin_file)
    source_kernel = source_root / "kernel"
    overlay_kernel = overlay_root / "kernel"
    if overlay_kernel.exists():
        shutil.rmtree(overlay_kernel)
    overlay_kernel.mkdir(parents=True)

    # Mirror the tree as symlinks, except the files this window edits.
    for current, directories, files in os.walk(source_kernel):
        current_path = Path(current)
        target_dir = overlay_kernel / current_path.relative_to(source_kernel)
        target_dir.mkdir(parents=True, exist_ok=True)
        # Build products include overlays themselves; they are output paths,
        # not compiler inputs, and traversing them would recurse forever.
        directories[:] = [name for name in directories
                          if name not in {".git", "build"}]
        for directory in directories:
            (target_dir / directory).mkdir(exist_ok=True)
        for name in files:
            relative_file = (current_path / name).relative_to(source_kernel)
            if relative_file.as_posix() in edited_files:
                continue
            (overlay_kernel / relative_file).symlink_to(current_path / name)

    for relative in edited_files:
        (overlay_kernel / relative).write_text(
            (source_kernel / relative).read_text(encoding="ascii"),
            encoding="ascii")
    if window["spin"] is not None:
        replace_once(overlay_kernel / spin_file, anchor,
                     anchor + spin(args[2], peer_only))
    replace_once(overlay_kernel / STALL_PROBE_FILE, STALL_PROBE_OFF,
                 STALL_PROBE_ON)
    for file, before, after in preparation:
        replace_once(overlay_kernel / file, before, after)
    if revert:
        for check_file, check, reverted in checks:
            replace_once(overlay_kernel / check_file, check, reverted)


if __name__ == "__main__":
    main()
