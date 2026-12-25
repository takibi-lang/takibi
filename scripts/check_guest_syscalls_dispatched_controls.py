#!/usr/bin/env python3
"""Controls for check_guest_syscalls_dispatched.py (#792)."""

from control_patch import replace_once
from check_guest_syscalls_dispatched import (
    RV32_TKB, RV32_UNSERVED, SYSCALL_TKB, kernel_sources, problems)
from pass_line import report_pass

PROBE = 'kernel/arch/arm64/kernel/protocol_trace_probe.tkb'
ASM = 'kernel/arch/arm64/kernel/signal_boundary_asm.S'
C_WORKLOAD = 'kernel/benchmarks/service_space/workload.c'
STATX_ARM = 'if (syscall_is_statx(number)) {'
YIELD_ARM = 'if (number == AARCH64_NR_SCHED_YIELD) {'


def main() -> int:
    sources = kernel_sources()
    assert not problems(sources), problems(sources)
    kernel = sources[SYSCALL_TKB]
    probe = sources[PROBE]
    assert kernel.count(YIELD_ARM) == 1  # the real dispatch arm
    controls = {
        # #665 itself: the probe issues 124 and the kernel has no arm for it.
        # Only the dispatch function's arm counts; the peer-safety helper's
        # comparison with the same constant is not a dispatch.
        'sched_yield arm removed': {SYSCALL_TKB: 'if (number == 99999) {'.join(
            kernel.rsplit(YIELD_ARM, 1))},
        'matching comparison outside dispatch is not an arm': {
            SYSCALL_TKB: 'if (number == 99999) {'.join(kernel.rsplit(YIELD_ARM, 1)) +
            '\nfn control(number: usize) -> bool { ' + YIELD_ARM + ' return true; } return false; }\n'},
        'unused probe constant for an undispatched number': {
            PROBE: probe + '\nconst SCHED_RR_INTERVAL_SYSCALL: usize = 127;\n'},
        'literal svc for an undispatched number': {
            PROBE: probe + '\nfn control() { svc5(127, 0, 0, 0, 0, 0); }\n'},
        'hex const svc for an undispatched number': {
            PROBE: probe + '\nconst CONTROL_NR: usize = 0x7F;\n'
                           'fn control() { svc5(CONTROL_NR, 0, 0, 0, 0, 0); }\n'},
        'svc number the check cannot read': {
            PROBE: probe + '\nfn control(n: usize) { svc5(n, 0, 0, 0, 0, 0); }\n'},
        'wrapper called with an undispatched number': {
            PROBE: probe + '\nfn svc5_control(number: usize, a: usize) -> usize {\n'
                           '    return svc5(number, a, 0, 0, 0, 0);\n}\n'
                           'fn control() { svc5_control(127, 0); }\n'},
        'wrapper that issues a second number the check cannot read': {
            PROBE: probe + '\nfn svc5_control(number: usize, a: usize) {\n'
                           '    svc5(number, a, 0, 0, 0, 0);\n    svc5(a, 0, 0, 0, 0, 0);\n}\n'},
        'forwarding function without the svc name': {
            PROBE: probe + '\nfn control(number: usize, a: usize) {\n'
                           '    svc5(number, a, 0, 0, 0, 0);\n}\n'},
        'asm mov x8 for an undispatched number': {
            ASM: sources[ASM] + '\n    mov x8, #127\n    svc #0\n'},
        'C raw-ABI call for an undispatched number': {
            C_WORKLOAD: replace_once(sources[C_WORKLOAD], 'call(172,', 'call(127,')},
        # #1726: a former private number, even listed as expected ENOSYS.
        'probe constant back at 453': {
            PROBE: replace_once(probe, 'WORKLOAD_PROGRESS_SYSCALL: usize = TAKIBI_NR_WORKLOAD_PROGRESS;',
                                'WORKLOAD_PROGRESS_SYSCALL: usize = 453;')},
        'literal svc of a former private number': {
            PROBE: probe + '\nfn control() { svc5(451, 0, 0, 0, 0, 0); }\n'},
        'private range no longer dispatched': {
            SYSCALL_TKB: replace_once(kernel, 'if (takibi_private_syscall(number)) {',
                                      'if (takibi_private_syscall(number + 1)) {')},
        # #2516: statx, whose only caller is a riscv32 program, without its arm.
        'an arm that only the rv32 table needs removed': {
            SYSCALL_TKB: replace_once(kernel, STATX_ARM, 'if (number == 99999) {')},
        'a row of the rv32 table without an arm': {
            RV32_TKB: replace_once(sources[RV32_TKB], '    414, 73 ', '    414, 72 ')},
        'an rv32 table shorter than it declares': {
            RV32_TKB: replace_once(sources[RV32_TKB], '    291, 291,', '    291,')},
    }
    for name, change in controls.items():
        for path, text in change.items():
            assert text != sources[path], name
        assert problems({**sources, **change}), name
    # The reviewed list accepts a listed number and refuses stale entries.
    undispatched = {PROBE: probe + '\nconst SCHED_RR_INTERVAL_SYSCALL: usize = 127;\n'}
    assert not problems({**sources, **undispatched}, {127: 'control'}), 'expected'
    assert problems(sources, {127: 'stale: nobody issues it'}), 'stale unissued'
    assert problems(sources, {124: 'stale: dispatched'}), 'stale dispatched'
    former = {PROBE: probe + '\nfn control() { svc5(452, 0, 0, 0, 0, 0); }\n'}
    assert problems({**sources, **former}, {452: 'control'}), 'former private listed'
    wrapper = {PROBE: probe + '\nfn svc5_control(number: usize, a: usize) -> usize {\n'
                              '    return svc5(number, a, 0, 0, 0, 0);\n}\n'
                              'fn control() { svc5_control(124, 0); }\n'}
    assert not problems({**sources, **wrapper}), 'wrapper called with a dispatched number'
    # The rv32 list accepts a row without an arm, and refuses one with an arm.
    RV32_UNSERVED[291] = 'control'
    try:
        no_statx = {SYSCALL_TKB: controls['an arm that only the rv32 table needs removed'][SYSCALL_TKB]}
        assert not problems({**sources, **no_statx}), 'listed rv32 row without an arm'
        assert problems(sources), 'a listed exception that has an arm'
    finally:
        del RV32_UNSERVED[291]
    # Prose is not code.
    assert not problems({**sources, PROBE: probe +
                         '\n// const X_SYSCALL: usize = 127; svc5(127, 0)\n'}), 'comment'
    report_pass('guest-syscalls-dispatched controls',
                f'production passes and {len(controls) + 4} undispatched or stale shapes fail',
                controls=len(controls) + 4)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
