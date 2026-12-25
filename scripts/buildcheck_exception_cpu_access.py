#!/usr/bin/env python3
"""Check real exception-array boundaries without assuming a scoped manual mint.

A plain per_cpu field cannot be borrowed, whichever way the CpuHere was made,
and neither can what a claim cell keeps. A global immutable mirror alias is
tested separately.
"""

import argparse
from pathlib import Path

from check_exception_cpu_snapshots import PATH, problems
from kernel_compile_flags import kernel_compile_flags
from overlay_jobs import run_overlay_cases
from pass_line import report_pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('compiler', type=Path)
    parser.add_argument('sources', nargs='+')
    args = parser.parse_args()
    repo = Path(__file__).resolve().parent.parent
    source = (repo / PATH).read_text(encoding='ascii')
    if problems(source):
        raise SystemExit('FAIL exception-cpu-access: production source policy is not positive')
    cases = []
    for field in ('fd_kind', 'fd_object'):
        cases.append(('capture.' + field,
                      '\nprivate fn exception_array_control(cpu: CpuHere) -> []usize { '
                      'return crash_snapshot_per_core[cpu].capture.' + field + ' as []usize; }\n',
                      False, ("plain per-CPU field 'crash_snapshot_per_core[cpu].capture." + field,)))
    cases.append(('claimed value by name', '''
private fn exception_claim_control(cpu: CpuHere) -> usize {
    return crash_snapshot_reading_per_core[cpu].scratch.value.staging.cpu;
}
''', False, ('private',)))
    cases.append(('immutable global alias',
                  '\nprivate let mirror_alias: *CrashSnapshot = &crash_snapshot_published[0];\n',
                  False, ('nothing protects the mutable global', 'crash_snapshot_published')))

    for store, field, result_type in [
            ('ddb_stopped_root', 'claimed', 'usize'),
            ('kernel_ddb_memory_access', 'address', 'usize'),
            ('crash_snapshot_capturing_per_core', 'active', 'bool'),
            ('crash_snapshot_per_core', 'capture.sequence', 'usize')]:
        code = ('\nprivate fn exception_integer_control(core: {0..<KERNEL_MAX_CORES as usize}) -> ' +
                result_type + ' { return ' + store + '[core].' + field + '; }\n')
        cases.append((store + ' integer index', code, False,
                      ('per-CPU store', 'indexed only by a CpuHere value')))
    cases.append(('claim released against another flag', """
private fn exception_read_flag_control(cpu: CpuHere, other: CpuHere) {
    let cell: &ClaimCell(CrashReadScratch) = &crash_snapshot_reading_per_core[cpu].scratch;
    let peer: &ClaimCell(CrashReadScratch) = &crash_snapshot_reading_per_core[other].scratch;
    match claim_cell_take(cell) {
        ClaimTake::Busy => {}
        ClaimTake::Taken(reader) => { claim_cell_give(peer, reader); }
    }
}
""", False, ('static value mismatch',)))
    for authority, accepts in [('MachineStopped', True), ('MachineStopPartial', False)]:
        code = ('\nprivate fn exception_stopped_control(stopped: borrow ' + authority +
                '[&kernel_world_stop], core: {0..<KERNEL_MAX_CORES as usize}) -> usize { '
                'return stopped_read(stopped, ddb_stopped_root[core].claimed); }\n')
        cases.append((authority + ' peer read', code, accepts,
                      ('not a parameter of type `borrow MachineStopped',)))

    def judge(case, result):
        name, _, accepts, expected = case
        output = result.stdout + result.stderr
        if ((result.returncode == 0) == accepts and
                (accepts or all(part in output for part in expected))):
            return None
        return f'FAIL exception-cpu-access: {name}: status={result.returncode}\n{output}'

    failures = run_overlay_cases(
        repo, 'takibi-exception-cpu-access-', cases,
        lambda case: (Path(PATH), source + case[1]),
        lambda overlay: [str(args.compiler.resolve()), *args.sources, *kernel_compile_flags(),
                         '--internal-allow-unused', '-o', str(overlay / 'check.o')], judge)
    for failure in failures:
        if failure:
            print(failure)
    if any(failures):
        return 1
    report_pass('exception-cpu-access',
                'real array, alias, CPU, reader-identity and stop controls match their checked boundaries',
                cases=len(cases))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
