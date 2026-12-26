#!/usr/bin/env python3
"""Faithful alias/association controls for unscoped exception CPU authority."""

from pathlib import Path
from check_exception_cpu_snapshots import PATH, problems
from control_patch import replace_once, replace_in_function
from pass_line import report_pass


def main():
    source = Path(PATH).read_text()
    assert not problems(source)
    cases = [
        source + '\nfn escape() { let array = crash_snapshot_per_core; }\n',
        source + '\nfn extra(core: {0..<KERNEL_MAX_CORES as usize}) { publish_begin(&crash_snapshot_published[core]); }\n',
        replace_in_function(source, 'fn crash_snapshot_copy_published(',
                            '&scratch.observed, &scratch.staging', '&scratch.staging, &scratch.observed'),
        replace_in_function(source, 'fn crash_snapshot_publish(',
                            'write.process_pid = crash_snapshot_per_core[cpu].capture.process_pid;',
                            'write.process_pid = crash_snapshot_per_core[cpu].capture.parent_pid;'),
        replace_in_function(source, 'fn crash_snapshot_publish(',
                            'let core: {0..<KERNEL_MAX_CORES as usize} = cpu_here_index(cpu);',
                            'let core: {0..<KERNEL_MAX_CORES as usize} = 0;'),
        replace_in_function(source, 'fn crash_snapshot_publish(',
                            'publish_commit(write, crash_snapshot_per_core[cpu].capture.sequence);',
                            'publish_commit(write, 1);'),
        source + '\nfn reset(cpu: CpuHere) { crash_snapshot_capturing_per_core[cpu].active = false; }\n',
        replace_once(source, 'struct publish CrashSnapshot {', 'struct CrashSnapshot {'),
    ]
    cases.extend([
        source + '\nprivate let mirror_alias: *CrashSnapshot = &crash_snapshot_published[0];\n',
        replace_in_function(source, 'fn crash_snapshot_publish(',
            'write.process_pid = crash_snapshot_per_core[cpu].capture.process_pid;',
            'write.process_pid = crash_snapshot_per_core[cpu].capture.process_pid; write.process_pid = 0;'),
        source + '\nfn rearm(cpu: CpuHere) { crash_snapshot_capturing_per_core[cpu].active = (0 == 1); }\n',
        source + '\nfn rearm(cpu: CpuHere) { let inactive = false; crash_snapshot_capturing_per_core[cpu].active = inactive; }\n',
    ])
    cases.extend([
        source + '\nfn stray(scratch: borrow &mut CrashReadScratch) -> usize { return scratch.observed.cpu; }\n',
        replace_in_function(source, 'fn crash_snapshot_copy_published(',
            'if (taken == 0)', 'if (taken == 99)'),
        replace_in_function(source, 'fn crash_snapshot_render_every_core(',
            'CrashSnapshotReadResult::Unpublished => { continue; }',
            'CrashSnapshotReadResult::Unpublished => {}'),
    ])
    cases.append(replace_in_function(source, 'fn crash_world_stop_report(',
        'crash_snapshot_shared_stopped(cpu, stopped);', 'crash_snapshot_shared_stopped(cpu, stopped); crash_snapshot_publish(cpu);'))
    for changed in cases:
        assert problems(changed)
    assert not problems(source + '\n// &crash_snapshot_per_core[cpu].capture is prose.\n')
    report_pass('exception-cpu-snapshots controls',
                'production/prose pass; stray readers, extra writers, field/slot substitution and capture rearming fail',
                controls=len(cases))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
