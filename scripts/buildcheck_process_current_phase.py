#!/usr/bin/env python3
"""Compile real process APIs to reject current authority across phase changes."""

import argparse
from pathlib import Path

from kernel_compile_flags import kernel_compile_flags
from overlay_jobs import run_overlay_cases
from pass_line import CaseCount, report_pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('compiler', type=Path)
    parser.add_argument('sources', nargs='+')
    args = parser.parse_args()
    repo = Path(__file__).resolve().parent.parent
    compiler = args.compiler.resolve()
    process = Path('kernel/kernel/process.tkb')
    source = (repo / process).read_text(encoding='ascii')
    cases = []
    # GitHub issues #829, #2154: the block queues on a tick-wake queue and
    # the yield on a Ready queue, so each takes the run guard first.
    for phase, transition, lead, extra in [
            ('Running', 'scheduled_process_yield', 'guard, ', ''),
            ('Running', 'scheduled_process_block', 'guard, ', ', ProcessWaitReason::ChildExit'),
            ('Running', 'scheduled_process_exit', 'guard, ', ''),
            ('Constructing', 'scheduled_process_finish_clone', 'guard, ', ', frame'),
            ('Constructing', 'scheduled_process_cancel_clone', 'guard, ', '')]:
        cases.append((transition, f'''
private fn current_phase_control(
        guard: borrow ProcessRunGuard[&scheduled_process_run_lock],
        current: borrow ProcessCurrent[process, ProcessState::{phase}],
        owner: borrow ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::{phase}],
        frame: borrow FrameRef[frame_process, ExceptionLevel::El0]) -> usize {{
    let next = {transition}({lead}owner, state{extra});
    let pid: usize = process_fixed_pid(&scheduled_process_record_current(current).fixed);
    {'scheduled_process_state_drop' if transition == 'scheduled_process_finish_clone' else 'scheduled_process_locked_state_drop'}(next);
    return pid;
}}
''', False))
    for reset in ['scheduled_process_table_clear', 'scheduled_process_table_init']:
        cases.append((reset, f'''
private fn current_phase_control(
        current: borrow ProcessCurrent[process, ProcessState::Running]) -> usize {{
    {reset}();
    return process_fixed_pid(&scheduled_process_record_current(current).fixed);
}}
''', False))
    cases.append(('consume before transition', '''
private fn current_phase_control(
        guard: borrow ProcessRunGuard[&scheduled_process_run_lock],
        current: ProcessCurrent[process, ProcessState::Running],
        owner: borrow ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::Running]) -> usize {
    let pid: usize = process_fixed_pid(&scheduled_process_record_current(current).fixed);
    process_current_end(current);
    let next = scheduled_process_yield(guard, owner, state);
    scheduled_process_locked_state_drop(next);
    return pid;
}
''', True))
    # These controls compile the real phase and completion boundaries.
    cases.extend([
        ('teardown requires Reapable', """
private fn root_teardown_control(
        owner: sink ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::Running],
        reserved: sink ProcessReserved[process, ProcessState::Reapable]) {
    let guard = scheduled_process_reap_teardown(owner, state, reserved);
    process_run_unlock(guard);
}
""", False, 'static value mismatch'),
        ('teardown rejects another generation', """
private fn root_teardown_control(
        owner: sink ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[other, ProcessState::Reapable],
        reserved: sink ProcessReserved[process, ProcessState::Reapable]) {
    let guard = scheduled_process_reap_teardown(owner, state, reserved);
    process_run_unlock(guard);
}
""", False, 'static value mismatch'),
        ('root release rejects Running state', """
private fn root_teardown_control(
        owner: borrow ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::Running],
        reserved: borrow ProcessReserved[process, ProcessState::Reapable])
        -> OrdinaryRootTeardown[process] {
    return address_space_release_reapable_root(owner, reserved, state);
}
""", False, 'static value mismatch'),
        ('root release rejects another generation', """
private fn root_teardown_control(
        owner: borrow ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[other, ProcessState::Reapable],
        reserved: borrow ProcessReserved[process, ProcessState::Reapable])
        -> OrdinaryRootTeardown[process] {
    return address_space_release_reapable_root(owner, reserved, state);
}
""", False, 'static value mismatch'),
        ('root backing release rejects another generation', """
private fn root_teardown_control(
        owner: borrow ScheduledProcessOwner[process],
        reserved: borrow ProcessReserved[process, ProcessState::Reapable],
        retired: sink OrdinaryRootTablesGone[other])
        -> OrdinaryReapComplete[process] {
    return address_space_finish_reapable_root(owner, reserved, retired);
}
""", False, 'static value mismatch'),
        ('root backing release rejects a caller supplied root', """
private fn root_teardown_control(
        owner: borrow ScheduledProcessOwner[process],
        reserved: borrow ProcessReserved[process, ProcessState::Reapable], alternate: AddressSpaceRoot)
        -> OrdinaryReapComplete[process] {
    return address_space_finish_reapable_root(owner, reserved, alternate);
}
""", False, 'OrdinaryRootTablesGone'),
        ('record removal requires ordinary completion', """
private fn root_teardown_control(
        guard: borrow ProcessRunGuard[&scheduled_process_run_lock],
        owner: sink ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::Reapable]) {
    scheduled_process_reap_remove(guard, owner, state);
}
""", False, 'OrdinaryReapComplete'),
        ('record removal rejects another generation completion', """
private fn root_teardown_control(
        guard: borrow ProcessRunGuard[&scheduled_process_run_lock],
        owner: sink ScheduledProcessOwner[process],
        complete: sink OrdinaryReapComplete[other]) {
    scheduled_process_reap_remove(guard, owner, complete);
}
""", False, 'static value mismatch'),
        ('teardown invalidates borrowed record', """
private fn root_teardown_control(
        owner: sink ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::Reapable],
        reserved: sink ProcessReserved[process, ProcessState::Reapable]) -> usize {
    let record = scheduled_process_record_owned(owner);
    let guard = scheduled_process_reap_teardown(owner, state, reserved);
    process_run_unlock(guard);
    return process_fixed_pid(&record.fixed);
}
""", False, "derived"),
        ('teardown after completed loan', """
private fn root_teardown_control(
        owner: sink ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::Reapable],
        reserved: sink ProcessReserved[process, ProcessState::Reapable]) -> usize {
    let pid: usize = process_fixed_pid(&scheduled_process_record_owned(owner).fixed);
    let guard = scheduled_process_reap_teardown(owner, state, reserved);
    process_run_unlock(guard);
    return pid;
}
""", True, ''),
    ])
    cases.extend([
        ('activation rejects reconstructed root', """
private fn root_entry_control(root: AddressSpaceRoot) {
    process_image_activate_root(root);
}
""", False, 'cannot unify AddressSpaceRoot with view ProcessCurrent'),
        ('resident page count rejects reconstructed root', """
private fn resident_count_control(root: AddressSpaceRoot) -> usize {
    return mmap_region_resident_pages(root);
}
""", False, 'cannot unify AddressSpaceRoot with view ProcessCurrent'),
        ('prepared commit rejects another owner generation', """
private fn root_entry_control(
        owner: borrow ScheduledProcessOwner[process],
        reserved: borrow ProcessReserved[process, ProcessState::Running],
        other: borrow ScheduledProcessOwner[another],
        other_reserved: borrow ProcessReserved[another, ProcessState::Running]) -> bool {
    match process_image_prepare_activation(owner, reserved) {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            match process_image_commit_activation(other, other_reserved, prepared) {
                AddressSpaceActivationCommitResult::Invalid => { return false; }
                AddressSpaceActivationCommitResult::Activated(_) => { return true; }
            }
        }
    }
}
""", False, 'static value mismatch'),
        ('prepared commit retains real authority', """
private fn root_entry_control(
        owner: borrow ScheduledProcessOwner[process],
        reserved: borrow ProcessReserved[process, ProcessState::Running]) -> bool {
    match process_image_prepare_activation(owner, reserved) {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            match process_image_commit_activation(owner, reserved, prepared) {
                AddressSpaceActivationCommitResult::Invalid => { return false; }
                AddressSpaceActivationCommitResult::Activated(_) => { return true; }
            }
        }
    }
}
""", True, ''),
        ('prepared expiry through real teardown', """
private fn root_entry_control(
        owner: sink ScheduledProcessOwner[process],
        reserved: sink ProcessReserved[process, ProcessState::Running]) -> bool {
    let mut handle: ProcessHandle = { owner.pool_index, owner.generation };
    match process_image_prepare_activation(owner, reserved) {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            let guard = process_run_lock();
            let running = scheduled_process_reserved_running(owner, reserved);
            let exited = scheduled_process_exit(guard, owner, running);
            scheduled_process_release_locked(owner, exited);
            match scheduled_process_exited_take(guard, handle) {
                ScheduledProcessExitedTakeResult::Missing => {
                    process_run_unlock(guard);
                    process_image_cancel_activation(prepared);
                    return false;
                }
                ScheduledProcessExitedTakeResult::Exited(resources) => {
                    let (reaper, reaping, reaper_reserved) = resources;
                    process_run_unlock(guard);
                    let removal = scheduled_process_reap_teardown(reaper, reaping, reaper_reserved);
                    process_run_unlock(removal);
                    let committed: AddressSpaceActivationCommitResult = process_image_commit_activation(owner, reserved, prepared);
                    scheduled_process_owner_drop(owner);
                    match committed {
                        AddressSpaceActivationCommitResult::Invalid => { return false; }
                        AddressSpaceActivationCommitResult::Activated(_) => { return true; }
                    }
                }
            }
        }
    }
}
""", False, "'reserved' was already consumed"),
    ])
    cases.extend([
        ('permanent boot prepared activation', """
private fn root_boot_control() -> bool {
    match address_space_prepare_boot_activation() {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            match address_space_commit_boot_activation(prepared) {
                AddressSpaceActivationCommitResult::Invalid => { return false; }
                AddressSpaceActivationCommitResult::Activated(root) => {
                    return root_slot_word(address_space_root_slot(root)) == 0;
                }
            }
        }
    }
}
""", True, ''),
        ('owner prepared token is not boot authority', """
private fn root_boot_control(
        owner: borrow ScheduledProcessOwner[process],
        reserved: borrow ProcessReserved[process, ProcessState::Running]) -> bool {
    match process_image_prepare_activation(owner, reserved) {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            match address_space_commit_boot_activation(prepared) {
                AddressSpaceActivationCommitResult::Invalid => { return false; }
                AddressSpaceActivationCommitResult::Activated(root) => { return true; }
            }
        }
    }
}
""", False, 'static value mismatch'),
    ])
    cases.extend([
        ('current prepared commit exhaustive match', """
private fn root_current_commit_control(
        current: borrow ProcessCurrent[process, ProcessState::Running]) -> bool {
    match process_image_prepare_current_activation(current) {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            match process_image_commit_current_activation(current, prepared) {
                AddressSpaceActivationCommitResult::Invalid => { return false; }
                AddressSpaceActivationCommitResult::Activated(_) => { return true; }
            }
        }
    }
}
""", True, ''),
        ('current prepared commit must be handled', """
private fn root_current_commit_control(
        current: borrow ProcessCurrent[process, ProcessState::Running]) {
    match process_image_prepare_current_activation(current) {
        AddressSpaceActivationPrepareResult::Invalid => {}
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            process_image_commit_current_activation(current, prepared);
        }
    }
}
""", False, "must-use result of 'process_image_commit_current_activation' must be handled"),
    ])
    for phase in ('Constructing', 'Running'):
        cases.append((f'clone parent lookup with {phase} current', f'''
private fn clone_parent_phase_control(
        current: borrow ProcessCurrent[process, ProcessState::{phase}],
        span: borrow PreemptOff[0]) -> ProcessCloneParentRoot {{
    return kernel_process_clone_parent_root(current, span);
}}
''', phase == 'Constructing', 'static value mismatch'))

    for before, after, accepts in [
            ("", "process_current_end(current);", True),
            ("process_current_end(current);", "", False)]:
        cases.append((f"resident count with {'live' if accepts else 'ended'} current", f'''
private fn resident_count_lifetime_control(
        current: sink ProcessCurrent[process, ProcessState::Running]) -> usize {{
    {before}
    let pages: usize = mmap_region_resident_pages(current);
    {after}
    return pages;
}}
''', accepts, "linear value 'current' was already consumed"))

    end_span = "preempt_span_end(preempt_span_for_resume(span));"
    for name, body, accept in [
            ("use CPU before task-start span ends",
             f"let core: usize = cpu_here_index(cpu); {end_span} return core;", True),
            ("use CPU after task-start span ends",
             f"{end_span} return cpu_here_index(cpu);", False)]:
        cases.append((name, f"""
private fn task_start_span_expiry_control(span: sink PreemptOff[1]) -> usize {{
    let mut cpu: CpuHere = preempt_span_start_cpu(span);
    {body}
}}
""", accept, "value 'cpu' is derived from linear value 'span'"))
    # GitHub issue #2620: a take that writes nothing into the record gives an
    # owner for that hold of the run lock only. A record taken again in a later
    # hold therefore has no second owner: the first one cannot be used.
    for take, taken, case, key, drop in [
            ('ready_take', 'Ready', 'Ready', 'handle: ProcessHandle',
             'scheduled_process_locked_state_drop'),
            ('constructing_take', 'Constructing', 'Constructing', 'handle: ProcessHandle',
             'scheduled_process_state_drop'),
            ('running_take', 'Running', 'Running', 'handle: ProcessHandle',
             'scheduled_process_state_drop'),
            ('blocked_take', 'Blocked', 'Blocked', 'handle: ProcessHandle',
             'scheduled_process_locked_state_drop'),
            ('blocked_take_slot', 'Blocked', 'Blocked', 'slot: ProcessSlot',
             'scheduled_process_locked_state_drop')]:
        name = key.split(':')[0]
        for inside, outside, accepts in [
                ('scheduled_process_owner_drop(owner);', '', True),
                ('', 'scheduled_process_owner_drop(owner);', False)]:
            cases.append((f"{take} owner {'within' if accepts else 'after'} its hold", f"""
private fn taken_owner_control({key}) {{
    let guard = process_run_lock();
    match scheduled_process_{take}(guard, {name}) {{
        ScheduledProcess{taken}TakeResult::Missing => {{ process_run_unlock(guard); }}
        ScheduledProcess{taken}TakeResult::{case}(resources) => {{
            let (owner, state) = resources;
            {drop}(state);
            {inside}
            process_run_unlock(guard);
            {outside}
        }}
    }}
}}
""", accepts, "value 'owner' is derived from linear value 'guard'"))
    cases.append(('one record taken in two holds', """
private fn taken_twice_control(handle: ProcessHandle) {
    let guard = process_run_lock();
    match scheduled_process_blocked_take(guard, handle) {
        ScheduledProcessBlockedTakeResult::Missing => { process_run_unlock(guard); }
        ScheduledProcessBlockedTakeResult::Blocked(resources) => {
            let (first, state) = resources;
            scheduled_process_locked_state_drop(state);
            process_run_unlock(guard);
            let later = process_run_lock();
            match scheduled_process_blocked_take(later, handle) {
                ScheduledProcessBlockedTakeResult::Missing => {}
                ScheduledProcessBlockedTakeResult::Blocked(again) => {
                    let (second, again_state) = again;
                    scheduled_process_locked_state_drop(again_state);
                    scheduled_process_owner_drop(second);
                }
            }
            process_run_unlock(later);
            scheduled_process_owner_drop(first);
        }
    }
}
""", False, "value 'first' is derived from linear value 'guard'"))
    # The owner that does outlive the hold is the one a start gives back: the
    # start has written Running into the record.
    cases.append(('a started owner outlives the hold', """
private fn started_owner_control(handle: ProcessHandle) {
    let guard = process_run_lock();
    match scheduled_process_ready_take(guard, handle) {
        ScheduledProcessReadyTakeResult::Missing => { process_run_unlock(guard); }
        ScheduledProcessReadyTakeResult::Ready(resources) => {
            let (owner, ready) = resources;
            let (started, reserved) = scheduled_process_probe_start(guard, owner, ready);
            process_run_unlock(guard);
            scheduled_process_release_reserved(started, reserved);
        }
    }
}
""", True, ''))
    # The image's handle is in the address space (GitHub issue #2372), so the
    # retired tables name both.
    cases.extend([
        ('reap image with its retired tables', """
private fn reap_image_owner_control(retired: borrow OrdinaryRootTablesGone[process]) {
    process_image_reap_teardown(retired);
}
""", True, ''),
        ('reap image with a root that is not retired', """
private fn reap_image_owner_control(root: AddressSpaceRoot) {
    process_image_reap_teardown(root);
}
""", False, 'cannot unify AddressSpaceRoot with OrdinaryRootTablesGone'),
    ])

    cases.extend([
        ('FD context release takes the process owner', """
private fn fd_context_owner_control(owner: borrow ScheduledProcessOwner[process]) {
    unified_fd_context_release_owned(owner);
}
""", True, ''),
        ('FD context release rejects a separate key and handle', """
private fn fd_context_owner_control(key: usize, words: ProcessPoolHandleWords) {
    unified_fd_context_release_words(key, words);
}
""", False, "'unified_fd_context_release_words' is a private function"),
    ])

    for recovery_index, accepts in [('process', True), ('other', False)]:
        cases.append((f'reap image recovery with {recovery_index} reservation', f"""
private fn reap_image_recovery_control(
        owner: borrow ScheduledProcessOwner[process],
        reserved: borrow ProcessReserved[process, ProcessState::Reapable],
        recovery: borrow ScheduledProcessState[{recovery_index}, ProcessState::Reapable]) {{
    process_image_reap_legacy_teardown(owner, reserved, recovery);
}}
""", accepts, 'static value mismatch'))
    cases.append(('image teardown rejects a foreign root and handle', """
private fn reap_image_root_control(
        root: AddressSpaceRoot, words: ProcessPoolHandleWords) {
    process_image_exec_teardown(root, words);
}
""", False, "'process_image_exec_teardown' is a private function"))

    cases.extend([
        ('image record release takes the address space', """
private fn image_record_release_control(root: AddressSpaceRoot) {
    process_image_record_release(root);
}
""", True, ''),
        ('image record release rejects a bare handle', """
private fn image_record_release_control(words: ProcessPoolHandleWords) {
    process_image_record_release_words(words);
}
""", False, "'process_image_record_release_words' is a private function"),
    ])

    for running_index, accepts in [('process', True), ('other', False)]:
        cases.append((f'selected signal with {running_index} Running', f"""
private fn selected_signal_generation_control(
        frame: borrow FrameRef[process, ExceptionLevel::El0],
        current: sink ProcessCurrent[{running_index}, ProcessState::Running])
        !{{may_block, changes_witness_ProcessCurrent}} {{
    kernel_signal_return_deliver_selected(frame, current);
}}
""", accepts, 'static value mismatch'))
    for level in ('El0', 'El1'):
        cases.append((f'selected restore refuses bare {level} frame', f"""
private fn selected_restore_context_control(
        frame: sink FrameRef[process, ExceptionLevel::{level}]) {{
    unsafe {{ el0_selected_context_resume(frame); }}
}}
""", False, 'SelectedEl0Restore'))

    image = Path('kernel/mm/process_image.tkb')
    image_source = (repo / image).read_text(encoding='ascii')
    walk = """    let result = process_image_clone_vm_begin(walk, destination);
    clone_parent_walk_end(walk);"""
    close = "    preempt_span_end(span);"
    clone_cases = [
        ('close parent walk before its span', f'{walk}\n{close}', True),
        ('close parent span before its walk', f'{close}\n{walk}', False),
        ('close a different span with the same index', f'{walk}\n{close}', True),
    ]
    for name, body, accepts in clone_cases:
        other = ''
        if name == 'close a different span with the same index':
            other = 'other: sink PreemptOff[0], '
            body = '    preempt_span_end(other);\n' + body
        cases.append((name, f'''
private fn clone_parent_walk_scope_control(
        {other}span: sink PreemptOff[0], parent: AddressSpaceRoot,
        destination: AddressSpaceRoot) -> ProcessCloneVmResult {{
    let slot: usize = root_slot_word(address_space_root_slot(parent));
    let generation: usize = address_space_root_generation(parent);
    let walk = clone_parent_walk(parent, slot, generation, span);
{body}
    return result;
}}
''', accepts, "cannot end authority 'span' while derived guard 'walk' is live", image))

    # GitHub issues #2135, #2620: a record's own fields are opened by a
    # reservation and not by an owner, which every take gives, and the
    # reservation ends where another CPU may have the process.
    backing = Path('kernel/kernel/process_backing_state.tkb')
    for authority, parameter, accepts in [
            ('owner', '', False),
            ('reserved', ', reserved: borrow ProcessReserved[process, held]', True)]:
        cases.append((f'own fields opened by {authority}', f"""
private fn own_fields_control(
        owner: borrow ScheduledProcessOwner[process]{parameter})
        -> ProcessPoolHandleWords {{
    let record: &ProcessRecord = scheduled_process_record_owned(owner);
    let mut words: ProcessPoolHandleWords =
        guarded_ref({authority}, record.backing_own.words);
    return words;
}}
""", accepts, 'ScheduledProcessOwner', backing))
    for name, end, accepts in [
            ('a creator writes before it publishes', '', True),
            ('a creator writes after it publishes',
             'scheduled_process_publish(guard, owner, pid, reserved);', False)]:
        cases.append((name, f"""
private fn publish_control(
        guard: borrow ProcessRunGuard[&scheduled_process_run_lock],
        owner: borrow ScheduledProcessOwner[process],
        reserved: sink ProcessReserved[process, ProcessState::Constructing], pid: usize) {{
    {end}
    process_fixed_set_start_time(owner, reserved, 1 as u64);
    process_reserved_end(reserved);
}}
""", accepts, "'reserved' was already consumed"))
    for name, end, accepts in [
            ('a reservation resumes once', '', True),
            ('a reservation is not kept past its resume',
             'process_reserved_end(reserved);', False),
            ]:
        cases.append((name, f"""
private fn resume_control(reserved: sink ProcessReserved[process, ProcessState::Running]) {{
    let resuming = process_resuming_new(reserved);
    process_current_end(resuming);
    {end}
}}
""", accepts, "'reserved' was already consumed"))
    for name, use, accepts in [
            ('a root read before a reservation is given back', 'before', True),
            ('a root read after a reservation is given back', 'after', False)]:
        read = ('let mut root: AddressSpaceRoot = '
                'scheduled_process_address_space_root_owned(owner, reserved);')
        cases.append((name, f"""
private fn given_back_control(
        guard: borrow ProcessRunGuard[&scheduled_process_run_lock],
        owner: borrow ScheduledProcessOwner[process],
        reserved: sink ProcessReserved[process, ProcessState::Running]) {{
    {read if use == 'before' else ''}
    let running = scheduled_process_reserved_running(owner, reserved);
    {read if use == 'after' else ''}
    let ready = scheduled_process_yield(guard, owner, running);
    scheduled_process_locked_state_drop(ready);
}}
""", accepts, "'reserved' was already consumed"))

    # The state of a reservation says what it may be used for.
    for name, state, body, accepts in [
            ('a start gives its Running token back', 'Running',
             'scheduled_process_state_drop('
             'scheduled_process_reserved_running(owner, reserved));', True),
            ('a new record gives no Running token', 'Constructing',
             'scheduled_process_state_drop('
             'scheduled_process_reserved_running(owner, reserved));', False),
            ('a reaper gives no Running token', 'Reapable',
             'scheduled_process_state_drop('
             'scheduled_process_reserved_running(owner, reserved));', False),
            ('a reaper installs no root', 'Reapable',
             'process_image_activate_owned_root(owner, reserved);\n'
             '    process_reserved_end(reserved);', False),
            ('a started process has no creator fields', 'Running',
             "process_fixed_set_start_time(owner, reserved, 1 as u64);\n"
             '    process_reserved_end(reserved);', False)]:
        cases.append((name, f"""
private fn reservation_state_control(
        owner: borrow ScheduledProcessOwner[process],
        reserved: sink ProcessReserved[process, ProcessState::{state}]) {{
    {body}
}}
""", accepts, 'static value mismatch'))

    def judge(case, result):
        name, _, accepts = case[:3]
        output = result.stdout + result.stderr
        status_ok = (result.returncode == 0) == accepts
        expected = case[3] if len(case) >= 4 else 'contains a live ProcessCurrent witness'
        diagnostic_ok = accepts or expected in output
        if status_ok and diagnostic_ok:
            return None
        return f'FAIL process-current-phase: {name}: status={result.returncode}\n{output}'

    failures = run_overlay_cases(
        repo, 'takibi-current-phase-', cases,
        lambda case: (case[4], (repo / case[4]).read_text(encoding='ascii') + case[1])
        if len(case) == 5 else (process, source + case[1]),
        lambda overlay: [str(compiler), *args.sources, *kernel_compile_flags(), '--internal-allow-unused',
                         '-o', str(overlay / 'check.o')],
        judge)
    ran = CaseCount()
    for failure in failures:
        ran.note()
        if failure is not None:
            print(failure)
    if any(failures):
        return 1
    report_pass('process-current-phase',
                'current phases, borrowed teardown, reconstructed roots, wrong-generation commits, prepared expiry, reservations, task-start CPU expiry and clone walk scope are checked on real kernel APIs',
                cases=ran.ran)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
