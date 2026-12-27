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
            ('Running', 'scheduled_process_exit', '', ''),
            ('Constructing', 'scheduled_process_finish_clone', 'guard, ', ', frame'),
            ('Constructing', 'scheduled_process_cancel_clone', '', '')]:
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
        state: sink ScheduledProcessState[process, ProcessState::Running]) {
    let guard = scheduled_process_reap_teardown(owner, state);
    process_run_unlock(guard);
}
""", False, 'static value mismatch'),
        ('teardown rejects another generation', """
private fn root_teardown_control(
        owner: sink ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[other, ProcessState::Reapable]) {
    let guard = scheduled_process_reap_teardown(owner, state);
    process_run_unlock(guard);
}
""", False, 'static value mismatch'),
        ('root release rejects Running state', """
private fn root_teardown_control(
        owner: borrow ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::Running])
        -> OrdinaryRootTeardown[process] {
    return address_space_release_reapable_root(owner, state);
}
""", False, 'static value mismatch'),
        ('root release rejects another generation', """
private fn root_teardown_control(
        owner: borrow ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[other, ProcessState::Reapable])
        -> OrdinaryRootTeardown[process] {
    return address_space_release_reapable_root(owner, state);
}
""", False, 'static value mismatch'),
        ('root backing release rejects another generation', """
private fn root_teardown_control(
        owner: borrow ScheduledProcessOwner[process],
        retired: sink OrdinaryRootTablesGone[other])
        -> OrdinaryReapComplete[process] {
    return address_space_finish_reapable_root(owner, retired);
}
""", False, 'static value mismatch'),
        ('root backing release rejects a caller supplied root', """
private fn root_teardown_control(
        owner: borrow ScheduledProcessOwner[process], alternate: AddressSpaceRoot)
        -> OrdinaryReapComplete[process] {
    return address_space_finish_reapable_root(owner, alternate);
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
        state: sink ScheduledProcessState[process, ProcessState::Reapable]) -> usize {
    let record = scheduled_process_record_owned(owner);
    let guard = scheduled_process_reap_teardown(owner, state);
    process_run_unlock(guard);
    return process_fixed_pid(&record.fixed);
}
""", False, "derived"),
        ('teardown after completed loan', """
private fn root_teardown_control(
        owner: sink ScheduledProcessOwner[process],
        state: sink ScheduledProcessState[process, ProcessState::Reapable]) -> usize {
    let pid: usize = process_fixed_pid(&scheduled_process_record_owned(owner).fixed);
    let guard = scheduled_process_reap_teardown(owner, state);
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
        running: borrow ScheduledProcessState[process, ProcessState::Running],
        other: borrow ScheduledProcessOwner[another],
        other_running: borrow ScheduledProcessState[another, ProcessState::Running]) -> bool {
    match process_image_prepare_activation(owner, running) {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            match process_image_commit_activation(other, other_running, prepared) {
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
        running: borrow ScheduledProcessState[process, ProcessState::Running]) -> bool {
    match process_image_prepare_activation(owner, running) {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            match process_image_commit_activation(owner, running, prepared) {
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
        running: sink ScheduledProcessState[process, ProcessState::Running]) -> bool {
    let mut handle: ProcessHandle = { owner.pool_index, owner.generation };
    match process_image_prepare_activation(owner, running) {
        AddressSpaceActivationPrepareResult::Invalid => { return false; }
        AddressSpaceActivationPrepareResult::Prepared(prepared) => {
            let guard = process_run_lock();
            let exited = scheduled_process_exit(owner, running);
            scheduled_process_release_locked(owner, exited);
            match scheduled_process_exited_take(guard, handle) {
                ScheduledProcessExitedTakeResult::Missing => {
                    process_run_unlock(guard);
                    process_image_cancel_activation(prepared);
                    return false;
                }
                ScheduledProcessExitedTakeResult::Exited(resources) => {
                    let (reaper, reaping) = resources;
                    process_run_unlock(guard);
                    let removal = scheduled_process_reap_teardown(reaper, reaping);
                    process_run_unlock(removal);
                    let committed: AddressSpaceActivationCommitResult = process_image_commit_activation(reaper, reaping, prepared);
                    match committed {
                        AddressSpaceActivationCommitResult::Invalid => { return false; }
                        AddressSpaceActivationCommitResult::Activated(_) => { return true; }
                    }
                }
            }
        }
    }
}
""", False, 'ProcessState::Reapable'),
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
        running: borrow ScheduledProcessState[process, ProcessState::Running]) -> bool {
    match process_image_prepare_activation(owner, running) {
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
        span: borrow PreemptOff[0]) -> ProcessCloneParentRoot !{{unsafe}} {{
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
private fn taken_owner_control({key}) !{{unsafe}} {{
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
private fn taken_twice_control(handle: ProcessHandle) !{unsafe} {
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
private fn started_owner_control(handle: ProcessHandle) !{unsafe} {
    let guard = process_run_lock();
    match scheduled_process_ready_take(guard, handle) {
        ScheduledProcessReadyTakeResult::Missing => { process_run_unlock(guard); }
        ScheduledProcessReadyTakeResult::Ready(resources) => {
            let (owner, ready) = resources;
            let (started, running) = scheduled_process_probe_start(guard, owner, ready);
            process_run_unlock(guard);
            scheduled_process_release(started, running);
        }
    }
}
""", True, ''))
    # The image's handle is in the address space (GitHub issue #2372), so the
    # retired tables name both.
    cases.extend([
        ('reap image with its retired tables', """
private fn reap_image_owner_control(retired: borrow OrdinaryRootTablesGone[process]) !{unsafe} {
    process_image_reap_teardown(retired);
}
""", True, ''),
        ('reap image with a root that is not retired', """
private fn reap_image_owner_control(root: AddressSpaceRoot) !{unsafe} {
    process_image_reap_teardown(root);
}
""", False, 'cannot unify AddressSpaceRoot with OrdinaryRootTablesGone'),
    ])

    cases.extend([
        ('FD context release takes the process owner', """
private fn fd_context_owner_control(owner: borrow ScheduledProcessOwner[process]) !{unsafe} {
    unified_fd_context_release_owned(owner);
}
""", True, ''),
        ('FD context release rejects a separate key and handle', """
private fn fd_context_owner_control(key: usize, words: ProcessPoolHandleWords) !{unsafe} {
    unified_fd_context_release_words(key, words);
}
""", False, "'unified_fd_context_release_words' is a private function"),
    ])

    for recovery_index, accepts in [('process', True), ('other', False)]:
        cases.append((f'reap image recovery with {recovery_index} reservation', f"""
private fn reap_image_recovery_control(
        owner: borrow ScheduledProcessOwner[process],
        recovery: borrow ScheduledProcessState[{recovery_index}, ProcessState::Reapable])
        !{{unsafe}} {{
    process_image_reap_legacy_teardown(owner, recovery);
}}
""", accepts, 'static value mismatch'))
    cases.append(('image teardown rejects a foreign root and handle', """
private fn reap_image_root_control(
        root: AddressSpaceRoot, words: ProcessPoolHandleWords) !{unsafe} {
    process_image_exec_teardown(root, words);
}
""", False, "'process_image_exec_teardown' is a private function"))

    cases.extend([
        ('image record release takes the address space', """
private fn image_record_release_control(root: AddressSpaceRoot) !{unsafe} {
    process_image_record_release(root);
}
""", True, ''),
        ('image record release rejects a bare handle', """
private fn image_record_release_control(words: ProcessPoolHandleWords) !{unsafe} {
    process_image_record_release_words(words);
}
""", False, "'process_image_record_release_words' is a private function"),
    ])

    for running_index, stack_index, accepts in [
            ('process', 'process', True), ('other', 'process', False), ('process', 'other', False)]:
        cases.append((f'selected signal with {running_index} Running and {stack_index} stack', f"""
private fn selected_signal_generation_control(
        frame: borrow FrameRef[process, ExceptionLevel::El0],
        current: sink ProcessCurrent[{running_index}, ProcessState::Running],
        admitted: sink SelectedEl0Stack[{stack_index}])
        !{{unsafe, may_block, changes_witness_ProcessCurrent}} {{
    kernel_signal_return_deliver_selected(frame, current, admitted);
}}
""", accepts, 'static value mismatch'))
    for park_words, accepts in [('words', True), ('other', False)]:
        cases.append((f'selected reserve parks using {park_words} storage', f"""
private fn selected_close_storage_control(
        frame: borrow FrameRef[process, ExceptionLevel::El0],
        current: sink ProcessCurrent[process, ProcessState::Running],
        admitted: sink SelectedEl0Stack[process], original: ProcessWaitIdentity,
        words: borrow &mut CloseContinuationStorage @ storage,
        other: borrow &mut CloseContinuationStorage @ alternate)
        !{{unsafe, may_block, requires_irq_unmasked, changes_witness_ProcessCurrent}} {{
    let reserved = kernel_process_selected_close_slot_reserve(admitted, current, frame, words);
    process_current_end(current);
    let parked = kernel_process_task_mutex_park_reserved(reserved, {park_words}, frame, original);
    kernel_process_close_slot_end(reserved);
}}
""", accepts, 'static value mismatch'))
    for level in ('El0', 'El1'):
        cases.append((f'selected restore refuses bare {level} frame', f"""
private fn selected_restore_context_control(
        frame: sink FrameRef[process, ExceptionLevel::{level}]) !{{unsafe}} {{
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
        destination: AddressSpaceRoot) -> ProcessCloneVmResult !{{unsafe}} {{
    let slot: usize = root_slot_word(address_space_root_slot(parent));
    let generation: usize = address_space_root_generation(parent);
    let walk = clone_parent_walk(parent, slot, generation, span);
{body}
    return result;
}}
''', accepts, "cannot end authority 'span' while derived guard 'walk' is live", image))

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
        lambda case: (image, image_source + case[1]) if len(case) == 5
        else (process, source + case[1]),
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
                'current phases, borrowed teardown, reconstructed roots, wrong-generation commits, prepared expiry, task-start CPU expiry and clone walk scope are checked on real kernel APIs',
                cases=ran.ran)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
